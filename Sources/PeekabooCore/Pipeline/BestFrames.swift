import CoreGraphics
import CoreImage
import Foundation

/// What is kept of one frame of a burst to compare it with the others (#132): how many of its faces have closed eyes, how
/// sharp it is and its picture in 24 × 16 cells, about 500 bytes.
public struct FrameLook: Sendable {
    /// The faces that count, at least half as wide as the widest (guests far behind do not), and those of them with both
    /// eyes closed. Core Image's flag takes narrow, laughing or lowered eyes for closed now and then: it orders the frames
    /// of a burst, and says nothing about a photo.
    public internal(set) var faces = 0, closed = 0
    /// The widest face, in pixels of the decoded picture (0: none).
    public internal(set) var faceWidth = 0
    /// How sharp those faces are (0: none), and how sharp the whole picture is: to compare with frames of the same size and
    /// pixel layout that show the same, never on a scale of its own. Pixels of ten bits a colour and half floats are read
    /// as gray, the others as green, and in a colourful photo the gray is less sharp (0.6 times in one).
    public internal(set) var detail: Float = 0, whole: Float = 0
    /// The picture's size in pixels, and its brightness in 24 × 16 cells, row after row.
    var wide = 0, high = 0, small: [UInt8] = []

    /// The long side a photo is decoded to for a look (`.screen` tier): sharpness compares only between pictures reduced
    /// alike, and a 24 MP JPEG comes at a quarter of its size, all in the JPEG engine.
    public static let longSide = 1350

    static let columns = 24, rows = 16

    /// The picture shows the same: these cells, moved by up to a twelfth of the picture. Pictures of other sizes are not
    /// reduced alike, and frames 1.2 times brighter are an exposure bracket: neither is compared.
    public func looksLike(_ other: FrameLook) -> Bool {
        let light = small.reduce(0) { $0 + Int($1) }, otherLight = other.small.reduce(0) { $0 + Int($1) }
        guard wide == other.wide, high == other.high, max(light, otherLight) * 5 <= min(light, otherLight) * 6 else { return false }
        return (-2...2).contains { dy in (-2...2).contains { dx in Self.correlation(small, other.small, dx, dy) >= 0.8 } }
    }

    /// Pearson's correlation of the cells that overlap when `b` is shifted. A variance under 16 counts as 16, so that a
    /// blank wall looks like nothing.
    private static func correlation(_ a: [UInt8], _ b: [UInt8], _ dx: Int, _ dy: Int) -> Double {
        var n = 0, sumA = 0, sumB = 0, squaresA = 0, squaresB = 0, products = 0
        for y in max(0, -dy)..<min(rows, rows - dy) {
            for x in max(0, -dx)..<min(columns, columns - dx) {
                let p = Int(a[y * columns + x]), q = Int(b[(y + dy) * columns + x + dx])
                n += 1
                sumA += p; sumB += q
                squaresA += p * p; squaresB += q * q; products += p * q
            }
        }
        let count = Double(n), meanA = Double(sumA) / count, meanB = Double(sumB) / count
        let varianceA = max(Double(squaresA) / count - meanA * meanA, 16)
        let varianceB = max(Double(squaresB) / count - meanB * meanB, 16)
        return (Double(products) / count - meanA * meanB) / (varianceA * varianceB).squareRoot()
    }
}

extension FrameLook {
    /// A look at `image`; nil when it is under 24 × 16 pixels. `eyes`: find the faces and whether their eyes are closed,
    /// most of the cost (12 ms of CPU for one face, 30 for nine; the rest takes 1.4, on an M4 Pro). Never on the main
    /// thread, and with `eyes` on one thread at a time.
    public init?(_ image: DecodedImage, eyes: Bool = true) {
        guard let look = image.withPicture({ FrameLook($0, of: image, eyes: eyes) }) else { return nil }
        self = look
    }

    /// Core Image's face detector, which tells closed eyes; Vision's face search, which the app has too, does not.
    private static let detector = CIDetector(ofType: CIDetectorTypeFace, context: nil, options: [
        CIDetectorAccuracy: CIDetectorAccuracyHigh, CIDetectorMinFeatureSize: 0.03,
    ])

    /// `picture`: over the pixels of `image`, which can be read meanwhile (`DecodedImage.withPicture`).
    private init?(_ picture: CGImage, of image: DecodedImage, eyes: Bool) {
        let pixels = image.pixels
        guard pixels.width >= Self.columns, pixels.height >= Self.rows else { return nil }
        // Ten bits a colour and half floats have no byte to read in place: a gray copy.
        var gray: CGContext?
        let plane: Plane
        switch pixels.layout {
        case .rgba8, .bgra8: plane = Plane(pixels, byte: 1)
        case .argb8: plane = Plane(pixels, byte: 2)
        case .rgba16: plane = Plane(pixels, byte: 3)
        case .bgr10a2, .rgba16f:
            gray = CGContext(data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: pixels.width,
                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            gray?.draw(picture, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
            guard let copy = gray?.data else { return nil }
            plane = Plane(base: UnsafeRawPointer(copy).assumingMemoryBound(to: UInt8.self), row: pixels.width, step: 1,
                          width: pixels.width, height: pixels.height)
        }
        defer { withExtendedLifetime(gray) {} }
        self.init()
        if eyes {
            let found = Self.detector?.features(in: CIImage(cgImage: picture), options: [
                CIDetectorEyeBlink: true, CIDetectorImageOrientation: Int(image.orientation.rawValue),
            ]) as? [CIFaceFeature] ?? []
            let widest = found.map(\.bounds.width).max() ?? 0
            let counted = found.filter { $0.bounds.width * 2 >= widest }
            faces = counted.count
            closed = counted.filter { $0.leftEyeClosed && $0.rightEyeClosed }.count
            faceWidth = Int(widest)
            // Pixels of the stored picture, from its bottom left, whatever its orientation.
            detail = plane.detail(in: counted.map {
                CGRect(x: $0.bounds.minX, y: CGFloat(pixels.height) - $0.bounds.maxY, width: $0.bounds.width, height: $0.bounds.height)
            })
        }
        whole = plane.detail(in: [CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height)])
        (wide, high, small) = (pixels.width, pixels.height, plane.cells())
    }

    /// The picture's brightness, one byte a pixel: green, or the high byte of it.
    private struct Plane {
        let base: UnsafePointer<UInt8>
        /// Bytes from one row to the next, and from one pixel to the next.
        let row: Int, step: Int
        let width: Int, height: Int

        init(base: UnsafePointer<UInt8>, row: Int, step: Int, width: Int, height: Int) {
            (self.base, self.row, self.step, self.width, self.height) = (base, row, step, width, height)
        }

        /// `byte`: which one of a pixel.
        init(_ pixels: PixelBuffer, byte: Int) {
            self.init(base: UnsafeRawPointer(pixels.baseAddress + byte).assumingMemoryBound(to: UInt8.self),
                      row: pixels.bytesPerRow, step: pixels.layout.bytesPerPixel, width: pixels.width, height: pixels.height)
        }

        /// How sharp the picture is in `boxes` (pixels, from the top left; its outermost pixels left out): the mean square
        /// of 4c - left - right - above - below, over the square of the mean brightness. 0 for none, or a black one.
        func detail(in boxes: [CGRect]) -> Float {
            var squares = 0.0, light = 0.0, count = 0.0
            for box in boxes {
                let left = max(1, Int(box.minX)), right = max(left, min(width - 1, Int(box.maxX)))
                let top = max(1, Int(box.minY)), bottom = max(top, min(height - 1, Int(box.maxY)))
                for y in top..<bottom {
                    let line = base + y * row
                    var lineSquares: Int64 = 0, lineLight: Int64 = 0
                    for x in left..<right {
                        let i = x * step, c = Int32(line[i])
                        let v = 4 &* c &- Int32(line[i - step]) &- Int32(line[i + step]) &- Int32(line[i - row]) &- Int32(line[i + row])
                        lineSquares &+= Int64(v &* v)
                        lineLight &+= Int64(c)
                    }
                    squares += Double(lineSquares)
                    light += Double(lineLight)
                }
                count += Double((right - left) * (bottom - top))
            }
            return light > 0 ? Float(squares * count / (light * light)) : 0
        }

        /// The picture in 24 × 16 cells, each the mean of every fourth row of it.
        func cells() -> [UInt8] {
            (0..<columns * rows).map { cell in
                let x = cell % columns, y = cell / columns
                let xs = x * width / columns..<(x + 1) * width / columns
                var sum = 0, count = 0
                for line in stride(from: y * height / rows, to: (y + 1) * height / rows, by: 4) {
                    let line = base + line * row
                    for x in xs { sum &+= Int(line[x * step]) }
                    count += xs.count
                }
                return UInt8(sum / count)
            }
        }
    }
}

/// The best of `n` frames of a burst that look alike, or one with a better frame beside it.
public enum FrameMark: Equatable, Sendable { case best(of: Int), outdone }

/// Which frame of a burst is the best (#132).
public enum BestFrames {
    /// How many photos a burst has to be compared: a longer run is a time lapse, and comparing n frames may take n² / 2
    /// comparisons (up to 0.01 ms each).
    public static let sizes = 2...300

    /// The frames of a burst that look alike, the best of each group first. nil: could not be decoded.
    public static func groups(_ looks: [FrameLook?]) -> [[Int]] {
        // The sharpest picture first, then the earliest: each group is what looks like its first.
        var left = looks.indices.filter { looks[$0] != nil }.sorted { (looks[$1]!.whole, $0) < (looks[$0]!.whole, $1) }
        var groups: [[Int]] = []
        while let first = left.first {
            var group = left.filter { $0 == first || looks[$0]!.looksLike(looks[first]!) }
            left.removeAll(where: group.contains)
            let faces = facesDecide(in: group, of: looks)
            func sharp(_ i: Int) -> Float { faces ? looks[i]!.detail : looks[i]!.whole }
            func closed(_ i: Int) -> Int { faces ? looks[i]!.closed : 0 }
            // Of those nearly as sharp as the sharpest (sharp frames of one person differ by up to 30 %), the one with the
            // fewest closed faces; then the sharper, the earlier. Open faces are not counted: how many are found goes up and
            // down by itself.
            let limit = 0.7 * group.map(sharp).max()!
            let best = group.filter { sharp($0) >= limit }.min { (closed($0), sharp($1), $0) < (closed($1), sharp($0), $1) }!
            group.removeAll { $0 == best }
            groups.append([best] + group)
        }
        return groups
    }

    /// Faces decide which frame of `group` is the best when more than half of its frames have one: fewer may be the
    /// detector's mistakes. Else the sharpness of the whole picture decides.
    public static func facesDecide(in group: [Int], of looks: [FrameLook?]) -> Bool {
        group.filter { (looks[$0]?.faces ?? 0) > 0 }.count * 2 > group.count
    }

    /// The mark of each frame of a burst; nil: nothing to say, as it looks like no other or could not be decoded.
    public static func judge(_ looks: [FrameLook?]) -> [FrameMark?] {
        var marks = [FrameMark?](repeating: nil, count: looks.count)
        for group in groups(looks) where group.count > 1 {
            for i in group { marks[i] = .outdone }
            marks[group[0]] = .best(of: group.count)
        }
        return marks
    }
}
