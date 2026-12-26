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
/// Before that the first painter and the first rows of a process that has drawn no text yet, and what a scrolled frame
/// asks of `TileLayout` among 100,000 photos.
func runTilesBench(_ args: ArraySlice<String>) throws {
    var side = 160, columns = 10, scale = 2, iterations = 300
    var it = args.makeIterator()
    while let arg = it.next() {
        switch (arg, it.next().flatMap { Int($0) }) {
        case ("--side", let value?) where (96...1024).contains(value): side = value
        case ("--columns", let value?) where (1...100).contains(value): columns = value
        case ("--scale", let value?) where (1...4).contains(value): scale = value
        case ("--iters", let value?) where value > 0: iterations = value
        default: throw TilesBenchError.usage
        }
    }
    let rows = 8, pixels = CGFloat(scale)
    let style = TileStyle.grid(side: CGFloat(side))
    // Of the size they are drawn at.
    let place = style.picture(.zero, in: CGRect(origin: .zero, size: style.cell)).size
    let width = Int((place.width * pixels).rounded()), height = Int((place.height * pixels).rounded())
    let pictures = (0..<rows * columns).compactMap { noise(width: width, height: height, seed: UInt64($0 + 1)) }
    let opaque = (0..<columns).compactMap { noise(width: width, height: height, seed: UInt64($0 + 1), alpha: .noneSkipFirst) }
    let surfaces = (0..<rows).compactMap { _ in TilePainter.surface(width: side * scale * columns, height: side * scale) }
    guard pictures.count == rows * columns, opaque.count == columns, surfaces.count == rows,
          let sRGB = CGColorSpace(name: CGColorSpace.sRGB) else { throw TilesBenchError.memory }
    /// A row of cells, each changed by `change`.
    func row(_ first: Int = 0, _ change: (inout TileCell, Int) -> Void = { _, _ in }) -> [TileCell] {
        (first..<first + columns).map { photo in
            var cell = TileCell(name: "IMG_\(4200 + photo).JPG", picture: pictures[photo],
                                marks: CullMarks(pick: true, rating: 3))
            change(&cell, photo)
            return cell
        }
    }
    let kinds: [(String, () -> [TileCell])] = [
        ("picture, name, flag, 3 stars", { row() }),
        ("the same, a Hangul name", { row { $0.name = "결혼식_본식_\(1000 + $1).JPG" } }),
        ("the same, a name that is cut", { row { $0.name = "2026-10-17_Ceremony_\(1000 + $1)_edit.JPG" } }),
        ("the same, a Hangul name that is cut", { row { $0.name = "결혼식 본식 하객 단체 사진 \(1000 + $1) 보정본.JPG" } }),
        ("the same, RAW, a burst, 2 labels", {
            row {
                $0.badge = .raw
                $0.burst = .init(number: $1 + 1, count: 12)
                $0.marks.labels = [ColorLabels(number: 4), ColorLabels(number: 6)]
            }
        }),
        ("the same, selected", { row { cell, _ in cell.isSelected = true } }),
        ("the same, an opaque picture", { row { $0.picture = opaque[$1] } }),
        // Core Graphics keeps a picture it has converted for the next time, so these are new ones in every round.
        ("the same, an sRGB picture", { row { cell, _ in cell.picture = cell.picture?.copy(colorSpace: sRGB) } }),
        ("the same, a picture that is scaled", {
            row { cell, _ in
                cell.picture = cell.picture?.cropping(to: CGRect(x: 0, y: 0, width: width / 2, height: height / 2))
            }
        }),
        ("a reject", { row { cell, _ in cell.marks = CullMarks(reject: true) } }),
        ("no marks", { row { cell, _ in cell.marks = CullMarks() } }),
        ("no marks, no name", { row { cell, _ in (cell.marks, cell.name) = (CullMarks(), "") } }),
        ("a name, no picture yet", { row { cell, _ in (cell.marks, cell.picture) = (CullMarks(), nil) } }),
    ]
    print("tiles bench: \(side) pt at \(scale)x, rows of \(columns), median of \(iterations) (fastest tenth)")

    func show(_ what: String, _ used: Usage) {
        print(what.padding(toLength: 34, withPad: " ", startingAt: 0)
            + String(format: "%6.2f ms CPU  %5.1f M instructions", used.ms, used.instructions / 1e6))
    }
    let painters = (0..<20).map { _ in cost { _ = TilePainter(style: style, scale: pixels) } }
    let painter = TilePainter(style: style, scale: pixels)
    show("the first painter", painters[0])
    let latin = kinds[0].1(), hangul = kinds[1].1()
    show("the first row", cost { painter.paint(latin, into: surfaces[0]) })
    show("the first row with Hangul names", cost { painter.paint(hangul, into: surfaces[0]) })
    show("another painter", median(painters))

    let layout = TileLayout.grid(count: 100_000, side: CGFloat(side), width: CGFloat(side * columns))
    let view = CGSize(width: layout.size.width, height: CGFloat(side * rows)), end = layout.size.height - view.height
    let frames = (0..<10_000).map {
        CGRect(origin: CGPoint(x: 0, y: (CGFloat($0) * 80).truncatingRemainder(dividingBy: end)), size: view)
    }
    var asked = 0
    let asking = cost {
        for frame in frames {
            for tile in layout.tiles(in: frame) where layout.frame(ofTile: tile).minY >= 0 {
                asked += layout.photos(on: tile).count
            }
        }
    }
    print(String(format: "the layout of 100,000 photos: %.2f us CPU a scrolled frame of %d photos",
                 asking.ms * 1e3 / Double(frames.count), asked / frames.count))

    var used = kinds.map { _ in [Usage]() }
    for _ in 0..<iterations {
        for (kind, make) in kinds.map(\.1).enumerated() {
            let cells = make()
            used[kind].append(cost { painter.paint(cells, into: surfaces[0]) })
        }
    }
    for (kind, (name, _)) in kinds.enumerated() {
        let cells = Double(columns), middle = median(used[kind])
        print("a cell, " + name.padding(toLength: 36, withPad: " ", startingAt: 0)
            + String(format: "%6.1f us CPU (%5.1f)  %5.0f k instructions", middle.ms * 1e3 / cells,
                     value(0.1, of: used[kind].map(\.ms)) * 1e3 / cells, middle.instructions / 1e3 / cells))
    }

    let page = (0..<rows).map { row($0 * columns) }
    var walls: [Double] = [], pages: [Usage] = []
    for _ in 0..<iterations {
        pages.append(cost {
            let started = Trace.now()
            DispatchQueue.concurrentPerform(iterations: rows) { painter.paint(page[$0], into: surfaces[$0]) }
            walls.append(Trace.ms(since: started))
        })
    }
    let middle = median(pages)
    print(String(format: "a page of %d rows of the first kind: %.2f ms wall (%.2f); a row %.2f ms CPU (%.2f), "
                    + "%.1f M instructions", rows, value(0.5, of: walls), value(0.1, of: walls), middle.ms / Double(rows),
                 value(0.1, of: pages.map(\.ms)) / Double(rows), middle.instructions / 1e6 / Double(rows)))
}

private enum TilesBenchError: Error, CustomStringConvertible {
    case usage, memory
    var description: String {
        self == .usage ? "usage: peekaboo-bench tiles [--side PT (from 96)] [--columns N] [--scale S] [--iters N]"
            : "no memory for the tiles"
    }
}

/// CPU time and instructions.
private struct Usage {
    let ms: Double, instructions: Double
}

/// What the process, which does nothing else, uses for `work`.
private func cost(_ work: () -> Void) -> Usage {
    func now() -> Usage {
        var info = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return Usage(ms: Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6,
                     instructions: Double(info.ri_instructions))
    }
    let before = now()
    work()
    let after = now()
    return Usage(ms: after.ms - before.ms, instructions: after.instructions - before.instructions)
}

/// The one below which `share` of `values` are: 0.5, the median.
private func value(_ share: Double, of values: [Double]) -> Double {
    values.sorted()[Int(Double(values.count - 1) * share)]
}

private func median(_ used: [Usage]) -> Usage {
    Usage(ms: value(0.5, of: used.map(\.ms)), instructions: value(0.5, of: used.map(\.instructions)))
}

/// A picture of noise, in the pixel format the thumbnails have unless told otherwise.
private func noise(width: Int, height: Int, seed: UInt64, alpha: CGImageAlphaInfo = .premultipliedFirst) -> CGImage? {
    guard let space = CGColorSpace(name: CGColorSpace.displayP3),
          let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space, bitmapInfo: alpha.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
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
