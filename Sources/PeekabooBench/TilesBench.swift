import CoreGraphics
import Foundation
import IOSurface
import PeekabooCore

/// `peekaboo-bench tiles [--side PT] [--columns N] [--scale S] [--iters N]`
///
/// The thumbnail grid's tiles (#115): what `TilePainter` takes for a cell in a row of them (default 10 cells of 160 pt at
/// 2x) on one thread, by what the cell shows, then for a page of eight such rows painted at once, as the grid paints what
/// scrolls into view. N rounds (default 300) in which every kind of cell takes its turn: the median, and the fastest
/// tenth, which is what it takes on a performance core that nothing else wants. Instructions are the same on a busy Mac.
/// Before that the process's first painter and the later ones, and what a scrolled frame asks of `TileLayout` among
/// 100,000 photos.
func runTilesBench(_ args: ArraySlice<String>) throws {
    var side = 160, columns = 10, scale = 2, iterations = 300
    var it = args.makeIterator()
    while let arg = it.next() {
        switch (arg, it.next().flatMap { Int($0) }) {
        case ("--side", let value?) where (32...1024).contains(value): side = value
        case ("--columns", let value?) where (1...100).contains(value): columns = value
        case ("--scale", let value?) where (1...4).contains(value): scale = value
        case ("--iters", let value?) where value > 0: iterations = value
        default: throw TilesBenchError.usage
        }
    }
    let rows = 8, pixels = CGFloat(scale)
    let style = TileStyle.grid(side: CGFloat(side))
    let surfaces = (0..<rows).compactMap { _ in TilePainter.surface(width: side * scale * columns, height: side * scale) }
    guard surfaces.count == rows else { throw TilesBenchError.surfaces }
    print("tiles bench: \(side) pt at \(scale)x, rows of \(columns), median of \(iterations) (fastest tenth)")

    var painters: [Double] = []
    for _ in 0..<20 {
        let started = Usage.now()
        _ = TilePainter(style: style, scale: pixels)
        painters.append(Usage.now().ms - started.ms)
    }
    print(String(format: "a painter: the first %.2f ms CPU, then %.2f ms", painters[0], value(0.5, of: painters)))
    let painter = TilePainter(style: style, scale: pixels)

    let layout = TileLayout.grid(count: 100_000, side: CGFloat(side), width: CGFloat(side * columns))
    var asked = 0
    let started = Usage.now()
    for frame in 0..<10_000 {
        let view = CGRect(x: 0, y: CGFloat(frame) * 80, width: layout.size.width, height: CGFloat(side * rows))
        for tile in layout.tiles(in: view) where layout.frame(ofTile: tile).minY >= 0 {
            asked += layout.photos(on: tile).count
        }
    }
    print(String(format: "the layout of 100,000 photos: %.2f us CPU a scrolled frame of %d photos",
                 (Usage.now().ms - started.ms) / 10, asked / 10_000))

    // As the thumbnail loader makes them: of the size they are drawn at.
    let place = style.picture(.zero, in: CGRect(origin: .zero, size: style.cell)).size
    let width = Int((place.width * pixels).rounded()), height = Int((place.height * pixels).rounded())
    let pictures = (0..<rows * columns).compactMap { noise(width: width, height: height, seed: UInt64($0 + 1)) }
    guard pictures.count == rows * columns else { throw TilesBenchError.surfaces }
    /// A row of cells, each changed by `change`.
    func row(_ first: Int = 0, _ change: (inout TileCell, Int) -> Void = { _, _ in }) -> [TileCell] {
        (first..<first + columns).map { photo in
            var cell = TileCell(name: "IMG_\(4200 + photo).JPG", picture: pictures[photo],
                                marks: CullMarks(pick: true, rating: 3))
            change(&cell, photo)
            return cell
        }
    }
    let kinds: [(String, [TileCell])] = [
        ("picture, name, flag, 3 stars", row()),
        ("the same, a Hangul name", row { $0.name = "결혼식_본식_\(1000 + $1).JPG" }),
        ("the same, a name that is cut", row { $0.name = "2026-10-17_Ceremony_\(1000 + $1)_edit.JPG" }),
        ("the same, RAW, a burst, 2 labels", row {
            $0.badge = .raw
            $0.burst = .init(number: $1 + 1, count: 12)
            $0.marks.labels = [ColorLabels(number: 4), ColorLabels(number: 6)]
        }),
        ("the same, selected", row { cell, _ in cell.isSelected = true }),
        ("a reject", row { cell, _ in cell.marks = CullMarks(reject: true) }),
        ("no marks", row { cell, _ in cell.marks = CullMarks() }),
        ("no marks, no name", row { cell, _ in (cell.marks, cell.name) = (CullMarks(), "") }),
        ("a name, no picture yet", row { cell, _ in (cell.marks, cell.picture) = (CullMarks(), nil) }),
        ("a picture that is scaled", row { cell, _ in
            cell.picture = cell.picture?.cropping(to: CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
        }),
    ]
    var used = kinds.map { _ in (ms: [Double](), instructions: [Double]()) }
    for _ in 0..<iterations {
        for (kind, cells) in kinds.map(\.1).enumerated() {
            let before = Usage.now()
            painter.paint(cells, into: surfaces[0])
            let after = Usage.now()
            used[kind].ms.append(after.ms - before.ms)
            used[kind].instructions.append(after.instructions - before.instructions)
        }
    }
    for (kind, (name, _)) in kinds.enumerated() {
        let cells = Double(columns), (ms, instructions) = used[kind]
        print("a cell, " + name.padding(toLength: 34, withPad: " ", startingAt: 0)
            + String(format: "%6.1f us CPU (%5.1f)  %5.0f k instructions", value(0.5, of: ms) * 1e3 / cells,
                     value(0.1, of: ms) * 1e3 / cells, value(0.5, of: instructions) / 1e3 / cells))
    }

    let page = (0..<rows).map { row($0 * columns) }
    var walls: [Double] = [], cpus: [Double] = [], instructions: [Double] = []
    for _ in 0..<iterations {
        let before = Usage.now(), started = Trace.now()
        DispatchQueue.concurrentPerform(iterations: rows) { painter.paint(page[$0], into: surfaces[$0]) }
        walls.append(Trace.ms(since: started))
        let after = Usage.now()
        cpus.append((after.ms - before.ms) / Double(rows))
        instructions.append((after.instructions - before.instructions) / Double(rows))
    }
    print(String(format: "a page of %d rows of the first kind: %.2f ms wall (%.2f); a row %.2f ms CPU (%.2f), "
                    + "%.0f k instructions", rows, value(0.5, of: walls), value(0.1, of: walls), value(0.5, of: cpus),
                 value(0.1, of: cpus), value(0.5, of: instructions) / 1e3))
}

private enum TilesBenchError: Error, CustomStringConvertible {
    case usage, surfaces
    var description: String {
        self == .usage ? "usage: peekaboo-bench tiles [--side PT] [--columns N] [--scale S] [--iters N]"
            : "no memory for the tiles"
    }
}

/// What the process, which does nothing else, has used so far.
private struct Usage {
    let ms: Double, instructions: Double

    static func now() -> Usage {
        var info = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return Usage(ms: Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6,
                     instructions: Double(info.ri_instructions))
    }
}

/// The one below which `share` of `values` are: 0.5, the median.
private func value(_ share: Double, of values: [Double]) -> Double {
    values.sorted()[Int(Double(values.count - 1) * share)]
}

/// A picture of noise in the pixel format the thumbnails have.
private func noise(width: Int, height: Int, seed: UInt64) -> CGImage? {
    let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let space = CGColorSpace(name: CGColorSpace.displayP3),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space, bitmapInfo: info),
          let pixels = context.data?.assumingMemoryBound(to: UInt32.self) else { return nil }
    var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    for pixel in 0..<width * height {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        pixels[pixel] = UInt32(truncatingIfNeeded: state) | 0xFF00_0000
    }
    return context.makeImage()
}
