import CoreGraphics
import Foundation
import ImageIO
import Metal
import PeekabooCore
import UniformTypeIdentifiers

/// `peekaboo-bench thumbs [file|folder …] [--size PX|WxH] [--iters N]`
///
/// The steps of a thumbnail (`ThumbnailLoader`) for each file in a box of pixels (default 96, the image list's; the grid's at
/// 160 pt and 2x is 296x256), on a utility-QoS thread as the app makes them: `first`, the smallest rendition in the file
/// (`Thumbnail.embedded`: its first call, with the file and ImageIO cold, and the median of the next N, default 5; "blurred" when
/// it has too few pixels for the box); `sharp`, then, the smallest rendition in the file with enough; `decode`, the image itself
/// through the viewer's decoder (`Thumbnail.decode`: wall and CPU time, the engines' not counted); "-" where the file gives none.
/// Then the median of N made from the viewer's `.preview` tier of the file and from its `.screen` tier (decoded first as the
/// pipeline does, at 512 and 3456 px, not timed), which the list uses when the pipeline holds them. Last, the wall time to fill
/// one screen of the list, 20 rows of a folder on the app's two utility lanes, from the files (decodes included), their previews
/// and their screen tiers. Without arguments: every image of `$PEEKABOO_CORPUS` (default ~/Library/Caches/peekaboo-corpus) but
/// `nav/`, which is the screenful, plus three synthetic 24 MP JPEGs of noise: bare, with an EXIF thumbnail, and with one and the
/// 1620×1080 preview cameras append (MPF; the corpus has no such file).
func runThumbsBench(_ args: ArraySlice<String>) throws {
    var box = PictureBox(width: 96, height: 96)
    var iterations = 5
    var paths: [String] = []
    var it = args.makeIterator()
    while let arg = it.next() {
        switch arg {
        case "--size":
            let sides = (it.next() ?? "").split(separator: "x").compactMap { Int($0) }
            guard let width = sides.first else { throw BenchError.usage(usage) }
            box = PictureBox(width: width, height: sides.last ?? width)
        case "--iters": iterations = Int(it.next() ?? "") ?? iterations
        default: paths.append((arg as NSString).expandingTildeInPath)
        }
    }
    let corpus = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"]
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/peekaboo-corpus").path)
    var temporary: URL?
    defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
    var files: [URL] = []
    var screenful: URL?
    if paths.isEmpty {
        for folder in ["jpeg", "formats", "raw", "hdr", "anim"] {
            files += imageFiles(in: corpus.appendingPathComponent(folder))
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("peekaboo-thumbs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        temporary = directory
        files += syntheticJPEGs(in: directory)
        screenful = corpus.appendingPathComponent("nav")
    } else {
        for path in paths {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                files += imageFiles(in: URL(fileURLWithPath: path))
                screenful = screenful ?? URL(fileURLWithPath: path)
            } else {
                files.append(URL(fileURLWithPath: path))
            }
        }
    }
    guard !files.isEmpty, let device = MTLCreateSystemDefaultDevice() else { throw BenchError.usage(usage) }
    print("thumbs bench: \(files.count) files, \(box.width)x\(box.height) px, utility QoS, first call and median of \(iterations)")
    let pool = PixelBufferPool(device: device)
    let decoder = ImageIODecoder()
    /// The viewer's `tier` of `url`, as its pipeline decodes it.
    func decoded(_ url: URL, _ tier: Tier) -> DecodedImage? {
        let config = PipelineConfig()
        return try? decoder.decode(url, tier: tier, targetLongSide: tier == .preview ? config.previewLongSide : config.screenLongSide,
                                   pool: pool)
    }
    func preview(_ url: URL) -> DecodedImage? { decoded(url, .preview) }
    /// The median of `iterations` calls of `make`, and what it made last.
    func measured(_ make: @escaping @Sendable () -> Thumbnail.Embedded) -> (made: Thumbnail.Embedded, ms: Double, cpu: Double) {
        var made = Thumbnail.Embedded.unreadable, times: [Double] = []
        let before = processCPU()
        for _ in 0..<iterations {
            let (value, ms) = onUtilityThread(make)
            made = value
            times.append(ms)
        }
        return (made, times.sorted()[times.count / 2], (processCPU() - before) / Double(iterations))
    }
    func column(_ text: String, _ width: Int) -> String {
        text + String(repeating: " ", count: max(1, width - text.count))
    }
    var byStep: [String: [Double]] = [:]
    var fromPreviews: [Double] = []
    var fromScreenTiers: [Double] = []
    let shown = box
    for url in files {
        let (_, cold) = onUtilityThread { Thumbnail.embedded(url, in: shown) }
        var line = column(url.lastPathComponent, 46)
        var firstIsSharp = false
        for step in ["first", "sharp", "decode"] {
            let width = ["first": 44, "sharp": 26, "decode": 40][step] ?? 0
            // The loader asks for no better picture than a sharp first one.
            guard step != "sharp" || !firstIsSharp else {
                line += column("", width)
                continue
            }
            let result = measured {
                guard step == "decode" else { return Thumbnail.embedded(url, in: shown, sharp: step == "sharp") }
                return Thumbnail.decode(url, in: shown, decoder: decoder, pool: pool).map { .picture($0, isSharp: true) } ?? .unreadable
            }
            guard case .picture(let image, let isSharp) = result.made else {
                line += column("\(step) -", width)
                continue
            }
            if step == "first" { firstIsSharp = isSharp }
            byStep[step, default: []].append(result.ms)
            line += column("\(step) \(image.width)x\(image.height) " + String(format: "%.2f ms", result.ms)
                           + (step == "first" ? String(format: " (cold %.2f)", cold) + (isSharp ? "" : " blurred") : "")
                           + (step == "decode" ? String(format: " (CPU %.1f)", result.cpu) : ""), width)
        }
        for (tier, label) in [(Tier.preview, "preview"), (.screen, "screen tier")] {
            guard let held = decoded(url, tier) else { continue }
            let result = measured { Thumbnail.make(from: held, in: shown).map { .picture($0, isSharp: true) } ?? .unreadable }
            // HDR and half-float tiers make none: the list asks the file then.
            guard case .picture = result.made else { continue }
            if tier == .preview { fromPreviews.append(result.ms) } else { fromScreenTiers.append(result.ms) }
            line += String(format: "%@ %dx%d %.2f ms  ", label, held.pixels.width, held.pixels.height, result.ms)
        }
        print(line)
    }
    for step in ["first", "sharp", "decode"] {
        guard let sorted = byStep[step]?.sorted() else { continue }
        print(String(format: "%@: %d files, median of the medians %.2f ms (%.2f–%.2f)", step, sorted.count,
                     sorted[sorted.count / 2], sorted.first ?? 0, sorted.last ?? 0))
    }
    for (label, times) in [("preview", fromPreviews), ("screen tier", fromScreenTiers)] where !times.isEmpty {
        let sorted = times.sorted()
        print(String(format: "from the viewer's %@: %d files, median of the medians %.3f ms (%.3f–%.3f)", label, sorted.count,
                     sorted[sorted.count / 2], sorted.first ?? 0, sorted.last ?? 0))
    }
    if let screenful {
        let rows = Array(imageFiles(in: screenful).prefix(20))
        guard !rows.isEmpty else { return }
        // As the list does: a job per row on a utility queue, two at a time.
        func fill(_ jobs: [@Sendable () -> Void]) -> Double {
            let queue = OperationQueue()
            queue.qualityOfService = .utility
            queue.maxConcurrentOperationCount = 2
            let started = Trace.now()
            for job in jobs { queue.addOperation(job) }
            queue.waitUntilAllOperationsAreFinished()
            return Trace.ms(since: started)
        }
        let fromFiles = fill(rows.map { url in
            {
                guard case .needsDecode = Thumbnail.embedded(url, in: shown) else { return }
                _ = Thumbnail.decode(url, in: shown, decoder: decoder, pool: pool)
            }
        })
        let previews = rows.compactMap(preview)
        let fromPreviewTiers = fill(previews.map { decoded in { _ = Thumbnail.make(from: decoded, in: shown) } })
        let screens = rows.compactMap { decoded($0, .screen) }
        let fromScreens = fill(screens.map { decoded in { _ = Thumbnail.make(from: decoded, in: shown) } })
        print(String(format: "a screenful: %d rows of %@ in %.1f ms from the files, %.1f ms from the viewer's previews, "
                     + "%.1f ms from its screen tiers (two utility lanes)", rows.count, screenful.lastPathComponent,
                     fromFiles, fromPreviewTiers, fromScreens))
    }
}

private let usage = "usage: peekaboo-bench thumbs [file|folder …] [--size PX|WxH] [--iters N]"

private enum BenchError: Error, CustomStringConvertible {
    case usage(String)
    var description: String { if case .usage(let text) = self { return text }; return "" }
}

/// Images of `folder` (not its subfolders), in name order.
private func imageFiles(in folder: URL) -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    return names.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".md") }.sorted().map { folder.appendingPathComponent($0) }
}

/// Run `body` on a utility-QoS thread, as the list makes thumbnails, and time it there.
private func onUtilityThread<T>(_ body: @escaping @Sendable () -> T) -> (T, Double) {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: (T, Double)?
    DispatchQueue.global(qos: .utility).async {
        let started = Trace.now()
        let value = body()
        result = (value, Trace.ms(since: started))
        done.signal()
    }
    done.wait()
    return result!
}

/// CPU time of the process so far, in ms (the hardware engines' is not in it).
private func processCPU() -> Double {
    var used = rusage()
    getrusage(RUSAGE_SELF, &used)
    return Double(used.ru_utime.tv_sec + used.ru_stime.tv_sec) * 1e3 + Double(used.ru_utime.tv_usec + used.ru_stime.tv_usec) / 1e3
}

/// 6000×4000 JPEGs of noise (photo-like entropy: the decode is not trivial): bare, with an EXIF thumbnail, and with one and a
/// 1620×1080 preview.
private func syntheticJPEGs(in directory: URL) -> [URL] {
    guard let large = noise(width: 6000, height: 4000), let small = noise(width: 1620, height: 1080),
          let bare = jpeg(large, embedThumbnail: false), let exif = jpeg(large, embedThumbnail: true),
          let preview = jpeg(small, embedThumbnail: false) else { return [] }
    return [("synthetic_24mp.jpg", bare), ("synthetic_24mp_exif_thumbnail.jpg", exif),
            ("synthetic_24mp_exif_mpf_preview.jpg", appending(preview, to: exif))].compactMap { name, data in
        let url = directory.appendingPathComponent(name)
        return (try? data.write(to: url)) == nil ? nil : url
    }
}

private func noise(width: Int, height: Int) -> CGImage? {
    var generator = SystemRandomNumberGenerator()
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    // Smooth gradients with noise: about what a camera JPEG at quality 0.9 holds.
    for y in 0..<height {
        for x in 0..<width {
            let p = (y * width + x) * 4
            let noise = UInt8(truncatingIfNeeded: generator.next() & 31)
            bytes[p] = UInt8(truncatingIfNeeded: x * 255 / width) &+ noise
            bytes[p + 1] = UInt8(truncatingIfNeeded: y * 255 / height) &+ noise
            bytes[p + 2] = 128 &+ noise
            bytes[p + 3] = 255
        }
    }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                   space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
}

private func jpeg(_ image: CGImage, embedThumbnail: Bool) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
    if embedThumbnail { properties[kCGImageDestinationEmbedThumbnail] = true }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
}

/// `primary` with `preview` appended as cameras do (CIPA DC-007): an APP2 "MPF" index of two images after its APP0 and APP1
/// segments, the second a full-HD large thumbnail.
private func appending(_ preview: Data, to primary: Data) -> Data {
    let bytes = [UInt8](primary)
    var insert = 2
    while insert + 4 <= bytes.count, bytes[insert] == 0xFF, bytes[insert + 1] == 0xE0 || bytes[insert + 1] == 0xE1 {
        insert += 2 + Int(bytes[insert + 2]) << 8 + Int(bytes[insert + 3])
    }
    func be(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).reversed().map { UInt8(value >> (8 * $0) & 0xFF) } }
    let entries = 8 + 2 + 12 + 4, payload = 4 + entries + 32, size = bytes.count + 4 + payload
    let index: [UInt8] = [0xFF, 0xE2] + be(payload + 2, 2) + Array("MPF\0MM".utf8) + be(42, 2) + be(8, 4)
        + be(1, 2) + be(0xB002, 2) + be(7, 2) + be(32, 4) + be(entries, 4) + be(0, 4)
        + be(0x2003_0000, 4) + be(size, 4) + be(0, 8) + be(0x0001_0002, 4) + be(preview.count, 4) + be(size - insert - 8, 4) + be(0, 4)
    return Data(bytes[..<insert] + index + bytes[insert...]) + preview
}
