import Foundation
import Metal
import PeekabooCore

/// `peekaboo-bench faces [file|folder …] [--iters N] [--screen PX]`
///
/// The face zoom's search (#105): `FaceDetector.faces` on each file's screen tier (decoded first as the pipeline does, at
/// 3456 px, not timed), on a utility-QoS thread as the viewer's idle work runs it. The process's first search (Vision
/// loaded and its model read) is reported apart; per file, the median of N more (default 5) and the faces found. Without
/// arguments: every image of `$PEEKABOO_CORPUS` (default ~/Library/Caches/peekaboo-corpus) in `faces/` (portraits of
/// four and five), `nav/`, `jpeg/` and `formats/`.
func runFacesBench(_ args: ArraySlice<String>) throws {
    var iterations = 5
    var screen = PipelineConfig().screenLongSide
    var paths: [String] = []
    var it = args.makeIterator()
    while let arg = it.next() {
        switch arg {
        case "--iters": iterations = max(Int(it.next() ?? "") ?? iterations, 1)
        case "--screen": screen = Int(it.next() ?? "") ?? screen
        default: paths.append((arg as NSString).expandingTildeInPath)
        }
    }
    if paths.isEmpty {
        let corpus = ProcessInfo.processInfo.environment["PEEKABOO_CORPUS"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/peekaboo-corpus").path
        paths = ["faces", "nav", "jpeg", "formats"].map { corpus + "/" + $0 }
    }
    var files: [URL] = []
    for path in paths {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
        if isDirectory.boolValue {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            files += names.filter { !$0.hasPrefix(".") && !$0.hasSuffix(".md") }.sorted()
                .map { URL(fileURLWithPath: path).appendingPathComponent($0) }
        } else {
            files.append(URL(fileURLWithPath: path))
        }
    }
    guard let device = MTLCreateSystemDefaultDevice(), !files.isEmpty else {
        throw FacesBenchError("usage: peekaboo-bench faces [file|folder …] [--iters N] [--screen PX] (needs Metal)")
    }
    let pool = PixelBufferPool(device: device)
    let decoder = ImageIODecoder()
    print("faces bench: \(files.count) files, screen tier \(screen) px, utility QoS, median of \(iterations)")
    var first: Double?
    var medians: [Double] = []
    var withFaces: [Double] = []
    for url in files {
        guard let tier = try? decoder.decode(url, tier: .screen, targetLongSide: screen, pool: pool) else {
            print("  \(url.lastPathComponent): not decoded")
            continue
        }
        if first == nil {
            let (_, ms) = onUtilityThread { FaceDetector.faces(in: tier) }
            first = ms
            print(String(format: "  first search of the process: %.1f ms (%@)", ms, url.lastPathComponent))
        }
        var times: [Double] = []
        var faces: [CGRect] = []
        for _ in 0..<iterations {
            let (found, ms) = onUtilityThread { FaceDetector.faces(in: tier) }
            faces = found
            times.append(ms)
        }
        let median = times.sorted()[times.count / 2]
        medians.append(median)
        if !faces.isEmpty { withFaces.append(median) }
        print(String(format: "  %@: %dx%d %@, %d face%@, %.1f ms", url.lastPathComponent, tier.pixels.width,
                     tier.pixels.height, "\(tier.pixels.layout)", faces.count, faces.count == 1 ? "" : "s", median))
    }
    func summary(_ values: [Double]) -> String {
        guard !values.isEmpty else { return "none" }
        let sorted = values.sorted()
        return String(format: "median %.1f ms, p90 %.1f ms, max %.1f ms (%d files)", sorted[sorted.count / 2],
                      sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))], sorted.last!, sorted.count)
    }
    print("per screen tier: " + summary(medians))
    print("with faces: " + summary(withFaces))
}

private struct FacesBenchError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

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
