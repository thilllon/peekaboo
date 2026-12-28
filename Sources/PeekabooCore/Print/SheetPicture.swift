import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A photo to print (#133), as it was when the print was asked for.
public struct SheetPhoto: Sendable {
    public let url: URL
    /// What its caption calls it.
    public let name: SheetName
    public let marks: CullMarks
    /// The turn and flips it has on screen.
    public let turn: CGImagePropertyOrientation

    public init(url: URL, name: SheetName, marks: CullMarks = CullMarks(), turn: CGImagePropertyOrientation = .up) {
        self.url = url
        self.name = name
        self.marks = marks
        self.turn = turn
    }
}

/// A photo decoded for paper (#133), in steps: only the decode takes the pipeline's idle time (`ImagePipeline.runWhenIdle`).
/// Off the main thread.
public struct SheetPicture: Sendable {
    private let decoded: DecodedImage
    private let turn: CGImagePropertyOrientation
    /// The picture's: never more than were decoded.
    private let longSide: Int

    /// Decodes `photo` at the smallest size that covers `longSide` pixels, chosen for the size it has as turned on screen, in
    /// SDR (`ImageDecoder.reduced`: a RAW from the JPEG the camera embedded when that is large enough); nil when it cannot be
    /// read.
    public init?(_ photo: SheetPhoto, decoder: ImageDecoder, pool: PixelBufferPool, longSide: (CGSize) -> Int) {
        guard let info = try? decoder.probe(photo.url) else { return nil }
        let (width, height) = (info.orientedWidth, info.orientedHeight)
        let wanted = longSide(Thumbnail.swapsAxes(photo.turn) ? CGSize(width: height, height: width)
                                                              : CGSize(width: width, height: height))
        guard let decoded = try? decoder.reduced(photo.url, longSide: wanted, pool: pool) else { return nil }
        self.decoded = decoded
        self.longSide = min(wanted, max(decoded.pixels.width, decoded.pixels.height))
        turn = photo.turn
    }

    /// The photo as turned on screen, at the size it was decoded for: 8 bits, Display P3.
    public func image() -> CGImage? {
        guard let image = Thumbnail.drawn(decoded, in: PictureBox(width: longSide, height: longSide)) else { return nil }
        guard turn != .up else { return image }
        let (width, height) = Thumbnail.swapsAxes(turn) ? (image.height, image.width) : (image.width, image.height)
        return Thumbnail.draw(image, size: (width, height), orientation: turn)
    }

    /// `image` as a JPEG, which Core Graphics writes into a PDF as it is: a tenth of the bytes, and nothing of the file but
    /// the pixels (no EXIF, no GPS). What is transparent is white, as the paper.
    public static func jpeg(_ image: CGImage) -> CGImage? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination), let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
