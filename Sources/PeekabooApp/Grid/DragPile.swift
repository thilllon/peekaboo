import CoreGraphics

/// The picture under the pointer while photos are dragged out of the grid (#115): the photo that was pulled, on top of some of
/// those that come along. How many come macOS writes beside it. Drawn from the pictures the grid shows, on any thread.
enum DragPile {
    /// The longer side of a photo in it, in points, and how far the picture goes beyond that.
    static let side: CGFloat = 96, margin: CGFloat = 16
    static let size = CGSize(width: side + 2 * margin, height: side + 2 * margin)
    /// How the photos lie, in degrees, the uppermost first.
    private static let turns: [CGFloat] = [0, -7, 6, -14, 12]
    /// No more photos are drawn than this.
    static var most: Int { turns.count }

    /// `pictures`: the uppermost first; nil: one that has none yet, a grey sheet.
    static func draw(_ pictures: [CGImage?], scale: CGFloat) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.displayP3)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.interpolationQuality = .high
        for (picture, turn) in zip(pictures, turns).reversed() {
            let pixels = picture.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: 3, height: 2)
            let fit = side / max(pixels.width, pixels.height), photo = CGSize(width: pixels.width * fit, height: pixels.height * fit)
            let rect = CGRect(x: -photo.width / 2, y: -photo.height / 2, width: photo.width, height: photo.height)
            context.saveGState()
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.rotate(by: turn * .pi / 180)
            // Its shadow parts it from a light window and from the photo below, the white line from a dark one.
            context.setShadow(offset: CGSize(width: 0, height: -scale), blur: 4 * scale, color: CGColor(gray: 0, alpha: 0.5))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(rect.insetBy(dx: -1, dy: -1))
            context.setShadow(offset: .zero, blur: 0, color: nil)
            if let picture { context.draw(picture, in: rect) } else {
                context.setFillColor(CGColor(gray: 0.6, alpha: 1))
                context.fill(rect)
            }
            context.restoreGState()
        }
        return context.makeImage()
    }
}
