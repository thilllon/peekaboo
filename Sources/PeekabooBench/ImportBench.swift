import Darwin
import Foundation
import PeekabooCore

/// `peekaboo-bench import <source> <to> [<backup>] [--files N] [--chunk MB]`
///
/// An import (#131) from a folder, or all of a card, into a new folder in `<to>` (and one in `<backup>`), which is deleted at the
/// end: what #169 measures cards, readers and disks with. First a plain read of the same files past the page cache, one after
/// another in pieces of `--chunk` MB (default 8), which is as fast as an import can be; then the import, checked, with where its
/// time went; then a second import into the same folder, which finds everything there. `--files`: only the first N. Nothing is
/// written to the source, not even an access time: a `<to>` in it is refused.
func runImportBench(_ args: ArraySlice<String>) throws {
    var paths: [URL] = [], count = Int.max, piece = 8 << 20
    var it = args.makeIterator()
    while let arg = it.next() {
        switch arg {
        case "--files": count = max(1, Int(it.next() ?? "") ?? count)
        case "--chunk": piece = max(16 << 10, Int((Double(it.next() ?? "") ?? 8) * 1_048_576) & ~(16 << 10 - 1))
        default: paths.append(URL(fileURLWithPath: (arg as NSString).expandingTildeInPath, isDirectory: true))
        }
    }
    guard (2...3).contains(paths.count), let source = ImportSource(folder: paths[0]) else {
        throw ImportBenchError.usage
    }
    // (Before anything is made: nothing is written into a source.)
    guard !paths.dropFirst().contains(where: source.holds) else {
        throw ImportBenchError.failed("choose a folder outside the one the photos come from")
    }
    let fm = FileManager.default
    let destinations = paths.dropFirst().map { $0.appendingPathComponent("peekaboo-bench-\(UUID().uuidString)", isDirectory: true) }
    defer { for url in destinations { try? fm.removeItem(at: url) } }
    for url in destinations { try fm.createDirectory(at: url, withIntermediateDirectories: false) }

    func list() throws -> (files: [ImageFile], ms: Double) {
        let start = Trace.now()
        let listing = try source.list() ?? .init()
        for line in listing.unread { print("not listed: \(line)") }
        return (Array(listing.files.prefix(count)), Trace.ms(since: start))
    }
    let request = ImportPlan.Request(sources: [source], destinations: destinations, folder: try ImportFolder("{date}"))
    func plan(_ files: [ImageFile]) throws -> (plan: ImportPlan, ms: Double, compared: Int) {
        var compared: [ImportPlan.Pair: Bool] = [:]
        let start = Trace.now()
        guard let plan = try ImportPlan.make(request, files: [files], compared: &compared) else { throw ImportBenchError.usage }
        return (plan, Trace.ms(since: start), compared.count)
    }
    func perSecond(_ bytes: Int64, _ seconds: Double) -> String { String(format: "%.0f MB/s", Double(bytes) / 1e6 / max(1e-9, seconds)) }

    let (files, listed) = try list()
    let bytes = files.reduce(Int64(0)) { $0 + $1.byteSize }
    print(String(format: "%@: %d files, %.1f MB; listed in %.1f ms", source.name, files.count, Double(bytes) / 1e6, listed))
    let read = try onUtility { try ImportSource.withoutAccessTimes { try plainRead(files, piece: piece) } }
    print("plain read     \(String(format: "%7.2f s", read))  \(perSecond(bytes, read))")

    let first = try onUtility { try plan(files) }
    if let space = first.plan.spaces.first(where: { !$0.isEnough }) {
        throw ImportBenchError.failed("not enough space on \(space.volume)")
    }
    let report = try onUtility { ImportCopier(first.plan, pieceSize: piece).run() }
    let timing = report.timing
    print("import         \(String(format: "%7.2f s", report.seconds))  \(perSecond(report.bytes, report.seconds))  "
        + String(format: "%.0f %% of the plain read; planned in %.1f ms", 100 * read / max(1e-9, report.seconds), first.ms))
    print(String(format: "  waiting for the source %.2f s, hashing %.2f, writing %.2f, flushing %.2f, checking %.2f", timing.waiting,
                 timing.hashing, timing.writing, timing.flushing, timing.checking))
    if !report.isAllWell { print(report.text) }

    let again = try list()
    let second = try onUtility { try plan(again.files) }
    print(String(format: "second import  listed in %.1f ms, planned in %.1f ms: %d files to copy, %d compared by content", again.ms, second.ms,
                 second.plan.items.count, second.compared))
}

private enum ImportBenchError: Error, CustomStringConvertible {
    case usage, failed(String)
    var description: String {
        switch self {
        case .usage: return "usage: peekaboo-bench import <source> <to> [<backup>] [--files N] [--chunk MB]"
        case .failed(let reason): return reason
        }
    }
}

/// `body` on a utility queue, as the app imports.
private func onUtility<T>(_ body: @escaping () throws -> T) throws -> T {
    nonisolated(unsafe) let body = body
    nonisolated(unsafe) var result: Result<T, Error>?
    let done = DispatchSemaphore(value: 0)
    DispatchQueue(label: "peekaboo.bench.import", qos: .utility).async {
        result = Result { try body() }
        done.signal()
    }
    done.wait()
    return try result!.get()
}

/// Reads `files` one after another past the page cache; the seconds it took.
private func plainRead(_ files: [ImageFile], piece: Int) throws -> Double {
    let memory = UnsafeMutableRawPointer.allocate(byteCount: piece, alignment: 16 << 10)
    defer { memory.deallocate() }
    let start = Trace.now()
    for file in files {
        let descriptor = open(file.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ImportBenchError.failed("\(file.name): \(String(cString: strerror(errno)))") }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_NOCACHE, 1)
        var got = read(descriptor, memory, piece)
        while got > 0 { got = read(descriptor, memory, piece) }
        guard got == 0 else { throw ImportBenchError.failed("\(file.name): \(String(cString: strerror(errno)))") }
    }
    return Trace.ms(since: start) / 1000
}
