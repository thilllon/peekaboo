import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One image file of the folder being browsed.
///
/// Identity is the file URL: two values for the same path are equal even when one
/// was created before the file was stat'ed. Cache validity uses `version`.
public struct ImageFile: Hashable, Sendable {
    public let url: URL
    public let name: String
    public let byteSize: Int64
    /// Content modification time (seconds since 1970); part of cache keys.
    public let modified: Double
    /// File identity (inode); stays stable across renames.
    public let fileID: UInt64
    /// The files of the same folder that go with this one (#107), by name: the RAW of a RAW+JPEG pair this JPEG
    /// stands for, and the `.xmp` sidecars of either. The listing finds them (`FolderScanner.scan`); a move, a copy, a
    /// rename (#125) or the Trash takes them along. Empty for nearly every file (no allocation).
    public let companions: [String]

    public init(url: URL, name: String, byteSize: Int64, modified: Double, fileID: UInt64, companions: [String] = []) {
        self.url = url
        self.name = name
        self.byteSize = byteSize
        self.modified = modified
        self.fileID = fileID
        self.companions = companions
    }

    /// The same file with other companions.
    public func with(companions: [String]) -> ImageFile {
        ImageFile(url: url, name: name, byteSize: byteSize, modified: modified, fileID: fileID, companions: companions)
    }

    /// The same file by the name it has now (`renames`: files the app renamed, #125, old URL to new), with the companions
    /// that still go with it: those renamed when it was, by their new names, or not renamed when it was not.
    public func following(_ renames: [URL: URL]) -> ImageFile {
        let to = renames[url]
        guard to != nil || !companions.isEmpty else { return self }
        let companions = companionURLs.compactMap { from in
            let now = renames[from]
            return (now == nil) == (to == nil) ? (now ?? from).lastPathComponent : nil
        }
        let url = to ?? url
        return ImageFile(url: url, name: url.lastPathComponent, byteSize: byteSize, modified: modified, fileID: fileID,
                         companions: companions)
    }

    /// The RAW of the RAW+JPEG pair this file stands for (#107): its companion that is a camera RAW; nil for nearly every
    /// file (no companions: one test).
    public var pairedRAW: URL? {
        guard !companions.isEmpty else { return nil }
        guard let raw = companions.first(where: Self.isRAW) else { return nil }
        return url.deletingLastPathComponent().appendingPathComponent(raw, isDirectory: false)
    }

    /// The companions' URLs, next to this file.
    public var companionURLs: [URL] {
        guard !companions.isEmpty else { return [] }
        let folder = url.deletingLastPathComponent()
        return companions.map { folder.appendingPathComponent($0, isDirectory: false) }
    }

    /// Whether `name` is this file's or a companion's, in any letter case, which most volumes ignore in a path typed in a shell.
    public func goes(by name: String) -> Bool {
        let name = name.lowercased()  // (for a camera's names a tenth of what `compare(_:options:)` takes)
        return self.name.lowercased() == name || companions.contains { $0.lowercased() == name }
    }

    /// Whether the file is a camera RAW, by its name: nothing is read.
    public var isRAW: Bool { Self.isRAW(name) }

    /// The same for a name, for a fifth of what it takes with `NSString.pathExtension`: the grid (#115) asks for every
    /// cell it makes.
    static func isRAW(_ name: String) -> Bool {
        FolderScanner.lowercasedExtension(name).map(CostModel.rawExtensions.contains) ?? false
    }

    /// Changes whenever the file's contents may have changed (size or modification time), and when another file got its name.
    public var version: String { "\(byteSize)-\(modified)-\(fileID)" }

    public static func == (a: ImageFile, b: ImageFile) -> Bool { a.url == b.url }
    public func hash(into hasher: inout Hasher) { hasher.combine(url) }
}

/// Progressive quality tiers. Lower tiers arrive first and are replaced by higher ones.
public enum Tier: Int, Comparable, Sendable, CaseIterable {
    /// Tiny, near-instant pixels (embedded preview / 1/8 DCT decode), long side ~256–512 px.
    case preview = 0
    /// Decoded to (at least) the pixel size of the largest screen's fit rectangle.
    case screen = 1
    /// Full resolution (needed only when zooming beyond the screen tier).
    case full = 2

    public static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
}

extension CGImagePropertyOrientation {
    /// What leads to it: the picture mirrored left to right or not, then its quarter turns clockwise.
    public var steps: (turns: Int, isMirrored: Bool) { Self.allSteps[Int(rawValue) - 1] }

    public init(turns: Int, isMirrored: Bool) {
        let turns = (turns % 4 + 4) % 4
        self.init(rawValue: UInt32(Self.allSteps.firstIndex { $0.turns == turns && $0.isMirrored == isMirrored }! + 1))!
    }

    /// The orientation of a picture of this one once it is turned by `turn` as it is shown (#126).
    public func turned(by turn: CGImagePropertyOrientation) -> CGImagePropertyOrientation {
        let first = steps, then = turn.steps
        // Mirrored, a turn clockwise goes the other way round.
        return Self(turns: then.turns + (then.isMirrored ? -first.turns : first.turns),
                    isMirrored: first.isMirrored != then.isMirrored)
    }

    /// The turn that takes this one back.
    public var inverse: CGImagePropertyOrientation { steps.isMirrored ? self : Self(turns: -steps.turns, isMirrored: false) }

    /// By EXIF value, from 1.
    private static let allSteps: [(turns: Int, isMirrored: Bool)] = [
        (0, false), (0, true), (2, false), (2, true), (3, true), (1, false), (1, true), (3, false),
    ]
}

/// Cheap metadata read without decoding pixels.
public struct ImageInfo: Sendable {
    /// Stored pixel size (before EXIF orientation).
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let orientation: CGImagePropertyOrientation
    public let typeIdentifier: String
    public let hasAlpha: Bool
    public let hasGainMap: Bool
    /// Pixels encoded with an HDR transfer function (BT.2100 PQ or HLG: 10-bit HEIF from cameras, HDR AVIF, HDR PNG).
    public let hdrTransfer: Bool
    public let frameCount: Int
    public let colorProfileName: String?
    public let exif: [String: String]
    /// Capture time, rating, subject area and camera, as the metadata sweep reads them (#168): the decode hands it to the
    /// sweep, which then does not read the file again.
    public let capture: CaptureMetadata

    public init(pixelWidth: Int, pixelHeight: Int, orientation: CGImagePropertyOrientation,
                typeIdentifier: String, hasAlpha: Bool, hasGainMap: Bool, hdrTransfer: Bool = false, frameCount: Int,
                colorProfileName: String?, exif: [String: String], capture: CaptureMetadata = CaptureMetadata()) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.orientation = orientation
        self.typeIdentifier = typeIdentifier
        self.hasAlpha = hasAlpha
        self.hasGainMap = hasGainMap
        self.hdrTransfer = hdrTransfer
        self.frameCount = frameCount
        self.colorProfileName = colorProfileName
        self.exif = exif
        self.capture = capture
    }

    /// Whether HDR decoding (`[decode] hdr`) changes its `.screen` and `.full` tiers: a gain map, or PQ / HLG pixels.
    public var hasHDRRendition: Bool { hasGainMap || hdrTransfer }

    /// A camera RAW (CR3, NEF, ARW, RAF, DNG, …): its full tier may come from a full-size JPEG embedded in the file
    /// (`RAWSource`).
    public var isCameraRAW: Bool {
        typeIdentifier.hasSuffix("raw-image") || UTType(typeIdentifier)?.conforms(to: .rawImage) == true
    }

    /// Whether the orientation swaps width and height (EXIF 5–8).
    public var swapsAxes: Bool { orientation.rawValue >= 5 && orientation.rawValue <= 8 }
    /// Displayed (oriented) size.
    public var orientedWidth: Int { swapsAxes ? pixelHeight : pixelWidth }
    public var orientedHeight: Int { swapsAxes ? pixelWidth : pixelHeight }

    /// That of the same image turned by `turn` as it is shown (#126).
    func turned(by turn: CGImagePropertyOrientation) -> ImageInfo {
        ImageInfo(pixelWidth: pixelWidth, pixelHeight: pixelHeight, orientation: orientation.turned(by: turn),
                  typeIdentifier: typeIdentifier, hasAlpha: hasAlpha, hasGainMap: hasGainMap, hdrTransfer: hdrTransfer,
                  frameCount: frameCount, colorProfileName: colorProfileName, exif: exif, capture: capture)
    }
}

/// Pixels of one tier of one image, ready for the GPU.
public struct DecodedImage: @unchecked Sendable {
    public let pixels: PixelBuffer
    public let tier: Tier
    /// Oriented size of the full-resolution image, so lower tiers can be laid out at final size.
    public let fullWidth: Int
    public let fullHeight: Int
    /// Orientation the renderer must still apply (`.up` when the decoder already applied it).
    public let orientation: CGImagePropertyOrientation
    /// Values may exceed 1.0 (HDR / EDR content).
    public let isHDR: Bool
    /// Wall time spent decoding, for tracing and the scheduler's cost model.
    public let decodeNanos: UInt64
    /// An early rendition of `tier` (same geometry, fewer bits: the first-pass scans of a progressive JPEG) delivered
    /// through a `PartialSink` while the exact decode continues. Never cached; the exact tier replaces it.
    public let isApproximate: Bool
    /// What a camera RAW's pixels were made from: the camera's JPEG embedded in the file, or the RAW data (nil: not a
    /// RAW, or another rendition of one, such as a CR3's HEVC).
    public let rawSource: RAWSource?

    public init(pixels: PixelBuffer, tier: Tier, fullWidth: Int, fullHeight: Int,
                orientation: CGImagePropertyOrientation, isHDR: Bool, decodeNanos: UInt64, isApproximate: Bool = false,
                rawSource: RAWSource? = nil) {
        self.pixels = pixels
        self.tier = tier
        self.fullWidth = fullWidth
        self.fullHeight = fullHeight
        self.orientation = orientation
        self.isHDR = isHDR
        self.decodeNanos = decodeNanos
        self.isApproximate = isApproximate
        self.rawSource = rawSource
    }

    /// The same pixels once the JPEG they are of was turned by `turn` (#126): shown turned as much. Those of a pair's RAW are of
    /// another file, which keeps its orientation: as they are.
    public func turned(by turn: CGImagePropertyOrientation) -> DecodedImage {
        guard rawSource == nil else { return self }
        let swapsAxes = turn.steps.turns % 2 == 1
        return DecodedImage(pixels: pixels, tier: tier, fullWidth: swapsAxes ? fullHeight : fullWidth,
                            fullHeight: swapsAxes ? fullWidth : fullHeight, orientation: orientation.turned(by: turn),
                            isHDR: isHDR, decodeNanos: decodeNanos, isApproximate: isApproximate, rawSource: rawSource)
    }
}

/// What the pixels of a camera RAW's tier were made from (`DecodedImage.rawSource`). At the full tier (100 % and
/// beyond) a RAW shows the full-size JPEG the camera embedded in it, when it has one (Canon CR3, Nikon NEF, Apple
/// ProRAW DNG; not Sony ARW or Fujifilm RAF, whose JPEGs are smaller), unless its RAW decode is asked for:
/// `PipelineConfig.embeddedJPEG` (`[decode] embedded_jpeg`) and `ImagePipeline.setDecodesRAW` (`view.raw`).
public enum RAWSource: Sendable, Equatable {
    /// The camera's JPEG: a preview, or at the full tier the full-size one.
    case jpeg
    /// The RAW data, asked for while the file holds a full-size JPEG.
    case raw
    /// The RAW data, because no JPEG in the file covers the tier: at the full tier, the file holds no full-size JPEG.
    case rawOnly
}

/// Where a decoder hands an early, approximate rendition of the tier it is decoding (`DecodedImage.isApproximate`),
/// from any thread, before the exact one is returned.
public struct PartialSink: Sendable {
    /// Whether an early rendition is still worth its cost (the image is on screen and this tier not yet decoded).
    public let wanted: @Sendable () -> Bool
    public let deliver: @Sendable (DecodedImage) -> Void

    public init(wanted: @escaping @Sendable () -> Bool, deliver: @escaping @Sendable (DecodedImage) -> Void) {
        self.wanted = wanted
        self.deliver = deliver
    }
}

public enum DecodeError: Error, Equatable {
    case unreadable(String)
    case unsupported(String)
    case outOfMemory

    /// Why `file` was not decoded, for its user.
    public static func reason(_ error: Error, for file: ImageFile) -> String {
        func detail(_ s: String, _ generic: String) -> String {
            s.isEmpty || s == file.name || s == file.url.path ? generic : "\(generic) (\(s))"
        }
        switch error as? DecodeError {
        case .unsupported(let s)?: return detail(s, "Unsupported format")
        case .unreadable(let s)?: return detail(s, "Damaged file or not an image")
        case .outOfMemory?: return "Not enough memory to decode it"
        case nil: return error.localizedDescription
        }
    }
}

/// Which shared resource a decode occupies, so the scheduler can bound concurrency per
/// resource: the hardware JPEG/HEVC engines (≈2 concurrent jobs), CPU decoders
/// (libjpeg-turbo, one core each) and everything else ImageIO does.
public enum DecodeLane: Sendable, Hashable, CaseIterable {
    case hardware
    case cpu
    case general
}

/// A decoder backend. Implementations must be thread-safe: the scheduler calls
/// them concurrently from several worker threads. A decode cannot be aborted once
/// started, so callers cancel before starting rather than during.
public protocol ImageDecoder: Sendable {
    func probe(_ url: URL) throws -> ImageInfo
    /// Decode one tier. `targetLongSide` bounds the output long side for `.preview`/`.screen`
    /// (the decoder may return up to ~2x larger when that is cheaper); ignored for `.full`.
    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool) throws -> DecodedImage
    /// `decode`, handing `partial` an early rendition first when the file allows a cheap one (progressive JPEG).
    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?) throws
        -> DecodedImage
    /// `decode(_:tier:targetLongSide:pool:partial:)`; `fromRAW`: a camera RAW's full tier comes from its RAW data even
    /// when the file holds a full-size JPEG (`RAWSource`). Other tiers and files ignore it.
    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?,
                fromRAW: Bool) throws -> DecodedImage
    /// `decode` in the dynamic range asked for, whatever `[decode] hdr` says for every other decode, before, after and at the
    /// same time (`view.hdr`, #130): HDR (`hdr`; throws when the file gives none), or SDR.
    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, hdr: Bool) throws -> DecodedImage
    /// The image itself at the smallest size that covers `longSide`, for a thumbnail: never a preview embedded in the file
    /// but a RAW's, and never HDR. On the lane of `.screen`.
    func reduced(_ url: URL, longSide: Int, pool: PixelBufferPool) throws -> DecodedImage
    /// The lane `decode` would use for this file and tier (cheap; `info` may be nil before probing).
    func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane
}

public extension ImageDecoder {
    func lane(for url: URL, info: ImageInfo?, tier: Tier) -> DecodeLane { .general }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?) throws
        -> DecodedImage {
        try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, partial: PartialSink?,
                fromRAW: Bool) throws -> DecodedImage {
        try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool, partial: partial)
    }

    func decode(_ url: URL, tier: Tier, targetLongSide: Int, pool: PixelBufferPool, hdr: Bool) throws -> DecodedImage {
        try decode(url, tier: tier, targetLongSide: targetLongSide, pool: pool)
    }

    func reduced(_ url: URL, longSide: Int, pool: PixelBufferPool) throws -> DecodedImage {
        try decode(url, tier: .screen, targetLongSide: longSide, pool: pool)
    }
}
