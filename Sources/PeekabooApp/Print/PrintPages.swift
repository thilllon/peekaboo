import AppKit
import PeekabooCore

/// The pages of a print (#133). AppKit asks for them one at a time: on the main thread for the print panel's preview, then,
/// once the panel is closed, on a thread of its own for the job, which it hands to the printer or writes as a PDF.
final class PrintPages: NSView {
    /// How it ended. `pages`: those drawn; nil when no job began (Cancel in the panel). `saved`: the PDF. `problem`: why it
    /// ended early, or the PDF is not whole. `unread`: the photos that gave no picture.
    struct End {
        let succeeded: Bool
        let pages: Int?
        let saved: URL?
        let problem: String?
        let unread: [String]
    }

    let photos: [SheetPhoto]
    private let pipeline: ImagePipeline
    /// A buffer pool of its own, which keeps nothing: the viewer's keeps the sizes the viewer decodes.
    private let pool: PixelBufferPool
    /// Set before the print runs. All but `onPreview` (main thread) are called on AppKit's thread.
    var isStopped: () -> Bool = { false }
    var onBegin: (_ pages: Int) -> Void = { _ in }
    var onPage: (_ page: Int) -> Void = { _ in }
    var onEnd: (End) -> Void = { _ in }
    /// Pictures of the preview are made: the panel draws it again.
    var onPreview: () -> Void = {}

    private let lock = NSLock()
    private var chosenLayout = SheetLayout()
    /// The main thread sets it, from the panel; the others read it.
    var layout: SheetLayout {
        get { lock.withLock { chosenLayout } }
        set { lock.withLock { chosenLayout = newValue } }
    }
    /// The job's, on AppKit's thread: the pages drawn (nil before it begins), and what went wrong.
    private var drawnPages: Int?
    private var problem: String?
    private var unread: [String] = []

    init(_ photos: [SheetPhoto], pipeline: ImagePipeline) {
        self.photos = photos
        self.pipeline = pipeline
        pool = PixelBufferPool(device: pipeline.pool.device, maxRetainedBytes: 0)
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    // MARK: AppKit's questions

    /// Asked again for each preview, with the paper chosen by then. Every page is this one rectangle, and `currentPage` says
    /// which it is: a page outside the view's frame would stay blank.
    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        guard let paper = NSPrintOperation.current?.printInfo.paperSize else { return false }
        setFrameSize(paper)
        range.pointee = NSRange(location: 1, length: layout.pages(of: photos.count))
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect { bounds }

    override func locationOfPrintRect(_ rect: NSRect) -> NSPoint { .zero }

    /// A preview begins a document too, but only the job's operation has a context.
    override func beginDocument() {
        super.beginDocument()
        guard NSPrintOperation.current?.context != nil else { return }
        drawnPages = 0
        forgetPreviews()
        let pages = layout.pages(of: photos.count)
        Trace.log("print: job of \(pages) pages begins, main thread \(Thread.isMainThread)")
        onBegin(pages)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let operation = NSPrintOperation.current, let context = NSGraphicsContext.current?.cgContext else { return }
        let started = Trace.now(), info = operation.printInfo, isJob = operation.context != nil, page = operation.currentPage
        if isJob { onPage(page) }
        // 300 dpi on paper, 200 in a PDF.
        let isWhole = draw(page: page - 1, in: SheetLayout.area(paper: info.paperSize, imageable: info.imageablePageBounds),
                           dpi: !isJob ? nil : info.jobDisposition == .spool ? 300 : 200, into: context)
        if Trace.enabled {
            Trace.log(String(format: "print: page %d of the %@ in %.2f ms, quality %@, main thread %@", page,
                             isJob ? "job" : "preview", Trace.ms(since: started),
                             operation.preferredRenderingQuality == .best ? "best" : "responsive", "\(Thread.isMainThread)"))
        }
        guard isJob else { return }
        // Stopped: AppKit drops the job, and the PDF begun, once this page returns.
        if isWhole { drawnPages = (drawnPages ?? 0) + 1 } else { info.jobDisposition = .cancel }
    }

    /// Draws page `page` (from 0) with its photos at `dpi`; nil: as far as they are made for the panel's preview, which is
    /// drawn on the main thread and never waits. False when the job must not go on.
    func draw(page: Int, in area: CGRect, dpi: CGFloat?, into context: CGContext) -> Bool {
        let layout = layout, onPage = layout.photos(on: page, of: photos.count)
        guard let dpi else {
            let pictures = previews(of: Preview(photos: onPage, pixels: layout.pixels(in: area.size, dpi: 72)))
            for i in onPage { layout.draw(pictures[i] ?? nil, in: area, into: context) }
            return true
        }
        for i in onPage {
            autoreleasepool {
                let longSide = { @Sendable in layout.pixels(of: $0, in: area.size, dpi: dpi) }
                let decoded = decode(i, longSide: longSide) { [self] in !isStopped() }
                guard !isStopped() else { return }
                let picture = decoded?.image().map { layout.cut($0, to: area.size) }
                if picture == nil { noteUnread(photos[i]) }
                layout.draw(picture.flatMap { SheetPicture.jpeg($0) ?? $0 }, in: area, into: context)
            }
            if isStopped() || problem != nil { return false }
        }
        return true
    }

    /// `photo` gives no picture: it is a grey box, and the end names it. With its folder gone (a card pulled out) so are the
    /// others: the job ends, and no paper is filled with grey boxes.
    private func noteUnread(_ photo: SheetPhoto) {
        unread.append(photo.url.lastPathComponent)
        let folder = photo.url.deletingLastPathComponent()
        if access(folder.path, F_OK) != 0 { problem = "Printing stopped: \(folder.lastPathComponent) is no longer there" }
    }

    /// Photo `i` decoded once the viewer has nothing to decode, so that browsing never waits for a page; nil when it cannot be
    /// read, or is not `wanted` any more before its turn comes. The idle slot is free again before the picture is scaled.
    private func decode(_ i: Int, longSide: @escaping @Sendable (CGSize) -> Int, while wanted: () -> Bool) -> SheetPicture? {
        let photo = photos[i], decoder = pipeline.decoder, pool = pool
        let decode = { @Sendable in SheetPicture(photo, decoder: decoder, pool: pool, longSide: longSide) }
        // The main thread, were AppKit to draw a job there, must not wait: the pipeline needs it.
        guard !Thread.isMainThread else { return decode() }
        nonisolated(unsafe) var decoded: SheetPicture?  // written before the signal, read after it
        let ready = DispatchSemaphore(value: 0)
        let ticket = pipeline.runWhenIdle(lane: decoder.lane(for: photo.url, info: nil, tier: .screen), deferred: true) {
            decoded = decode()
            ready.signal()
        }
        while ready.wait(timeout: .now() + 0.1) == .timedOut {
            if !wanted(), pipeline.cancelWhenIdle(ticket) { return nil }
        }
        return decoded
    }

    // MARK: The panel's preview

    /// A page of the preview: known by its photos and the size of their pictures, not by its number.
    private struct Preview: Hashable {
        let photos: Range<Int>
        let pixels: Int
    }

    /// The pages the panel drew last, the newest at the end (32 at most: 2 MB each on A4, twice that when cropped), and the
    /// pictures of those made. Under `lock`, as `isMaking`: `makePreviews` runs, or is about to.
    private var asked: [Preview] = []
    private var previews: [Preview: [Int: CGImage?]] = [:]
    private var isMaking = false

    /// What there is of a page's pictures. The missing ones are made, then the panel draws the page again.
    private func previews(of page: Preview) -> [Int: CGImage?] {
        lock.withLock {
            asked.removeAll { $0 == page }
            asked.append(page)
            if asked.count > 32 { asked.removeFirst() }
            if previews[page] == nil, !isMaking {
                isMaking = true
                // By way of the main queue: once the panel has asked for all it shows.
                DispatchQueue.main.async { [weak self] in
                    DispatchQueue.global(qos: .utility).async { self?.makePreviews() }
                }
            }
            return previews[page] ?? [:]
        }
    }

    /// Makes the pages asked for, the newest first. The panel drops every page it has at each `onPreview` and asks for those
    /// in sight again: that is twice a round, for the first page made and when none is missing, and never for nothing made,
    /// or it would not end.
    private func makePreviews() {
        var made = 0
        while true {
            let next: Preview? = lock.withLock {
                previews = previews.filter { asked.contains($0.key) }
                let next = asked.last { previews[$0] == nil }
                isMaking = next != nil
                return next
            }
            guard let next else { break }
            let isAsked = { [self] in lock.withLock { asked.contains(next) } }
            var pictures: [Int: CGImage?] = [:]
            for i in next.photos {
                pictures[i] = .some(decode(i, longSide: { _ in next.pixels }, while: isAsked)?.image())
            }
            lock.withLock { if asked.contains(next) { previews[next] = pictures } }
            made += 1
            if made == 1 { DispatchQueue.main.async { [weak self] in self?.onPreview() } }
        }
        if made > 1 { DispatchQueue.main.async { [weak self] in self?.onPreview() } }
    }

    private func forgetPreviews() { lock.withLock { (asked, previews) = ([], [:]) } }

    // MARK: The end

    /// The print ended, however it did, on AppKit's thread. A PDF that was stopped is gone by now.
    @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        forgetPreviews()
        let info = operation.printInfo
        let saved = success && info.jobDisposition == .save
            ? info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL : nil
        if let saved, !Self.isWhole(saved) { problem = "\(saved.lastPathComponent) is damaged: is the disk full?" }
        let pages = drawnPages.map(String.init) ?? "no"
        Trace.log("print: ended, success \(success), \(pages) pages, \(info.jobDisposition.rawValue), \(unread.count) not read"
                  + (problem.map { ", \($0)" } ?? ""))
        onEnd(End(succeeded: success, pages: drawnPages, saved: saved, problem: problem, unread: unread))
    }

    /// AppKit reports success for a PDF that a full disk cut short. The end of a whole one names the byte at which its table
    /// of objects begins, and there is `xref` with the first numbers (`0 28`), or an object (`12 0 obj`). With a few bytes lost
    /// before the table, that byte is inside it, a digit mostly.
    static func isWhole(_ pdf: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: pdf), let size = try? file.seekToEnd() else { return false }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: size - min(size, 1_024))) != nil, let end = try? file.readToEnd(),
              let start = end.range(of: Data("startxref".utf8), options: .backwards),
              let eof = end.range(of: Data("%%EOF".utf8), in: start.upperBound..<end.endIndex),
              let table = String(data: end[start.upperBound..<eof.lowerBound], encoding: .ascii)
                .flatMap({ UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), table < size,
              (try? file.seek(toOffset: table)) != nil, let there = try? file.read(upToCount: 32) else { return false }
        return String(decoding: there, as: UTF8.self)
            .range(of: "^(xref\\s+[0-9]+ [0-9]+|[0-9]+ [0-9]+ obj)", options: .regularExpression) != nil
    }
}
