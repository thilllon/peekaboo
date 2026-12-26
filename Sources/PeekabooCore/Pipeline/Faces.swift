import CoreGraphics
import Darwin
import Foundation
import ImageIO
import IOSurface

/// Faces in decoded pixels, found by Vision's face detector (#105).
///
/// Vision is loaded at the first search (`dlopen`), not linked: linked, it loads with the app, CoreML and Espresso with
/// it, and costs ~0.3 ms before `main` on every launch. Blocking: 8–15 ms for a 3456 px screen tier on an M4 Pro (a
/// 43 MP portrait of four: 13 ms), 0.1–0.5 s more for the first search of a process, which loads the model. Never call it
/// on the main thread.
public enum FaceDetector {
    /// The faces of `image`, each a rectangle in fractions of the picture as shown (its orientation applied, origin top
    /// left, y down), left to right. Empty when there is none, or when Vision cannot be loaded.
    public static func faces(in image: DecodedImage) -> [CGRect] {
        guard let vision = VisionFaces.shared else { return [] }
        return faces(in: image, boxes: vision.boxes)
    }

    /// `faces(in:)` with `boxes` standing for Vision (tests): it gets the picture over the pixels and their EXIF
    /// orientation, and returns Vision's boxes (fractions of the picture as shown, origin at the bottom left).
    static func faces(in image: DecodedImage,
                      boxes: (CGImage, CGImagePropertyOrientation) -> [CGRect]) -> [CGRect] {
        let pixels = image.pixels
        // A surface ImageIO decoded into is read on the CPU while it is locked (read only: the renderer's GPU reads go on).
        var surface: IOSurfaceRef?
        if case .surface(let decodedInto) = pixels.storage { surface = decodedInto }
        if let surface { IOSurfaceLock(surface, .readOnly, nil) }
        defer { if let surface { IOSurfaceUnlock(surface, .readOnly, nil) } }
        // Half floats (HDR) have no thumbnail bitmap info: their own layout's will do for finding faces.
        let info = Thumbnail.bitmapInfo(pixels.layout, pixels.alpha) ?? pixels.layout.cgBitmapInfo
        guard let picture = Thumbnail.image(over: pixels, bitmapInfo: info) else { return [] }
        // Vision's rectangles have their origin at the bottom left.
        return boxes(picture, image.orientation)
            .map { CGRect(x: $0.minX, y: 1 - $0.maxY, width: $0.width, height: $0.height) }
            .sorted { $0.midX != $1.midX ? $0.midX < $1.midX : $0.midY < $1.midY }
    }

    /// Vision could be loaded (tests).
    static var isAvailable: Bool { VisionFaces.shared != nil }
}

/// Vision's face rectangles through the Objective-C runtime, so that nothing links Vision (`FaceDetector`). The
/// protocols name the selectors of the classes they stand for, whose objects they are cast to.
private final class VisionFaces: @unchecked Sendable {
    @objc protocol RequestHandler {
        @objc(initWithCGImage:orientation:options:)
        init(cgImage: CGImage, orientation: CGImagePropertyOrientation, options: [AnyHashable: Any])
        @objc(performRequests:error:)
        func perform(_ requests: [Any]) throws
    }

    @objc protocol Request {
        var results: [Any]? { get }
    }

    @objc protocol Observation {
        var boundingBox: CGRect { get }
    }

    /// Nil when Vision cannot be loaded.
    static let shared = VisionFaces()

    private let request: NSObject.Type
    private let handler: RequestHandler.Type

    private init?() {
        guard dlopen("/System/Library/Frameworks/Vision.framework/Vision", RTLD_LAZY) != nil,
              let request = NSClassFromString("VNDetectFaceRectanglesRequest") as? NSObject.Type,
              let handler: AnyClass = NSClassFromString("VNImageRequestHandler") else { return nil }
        self.request = request
        self.handler = unsafeBitCast(handler, to: RequestHandler.Type.self)
    }

    /// Vision's bounding boxes of the faces in `image` shown with `orientation`: fractions, origin at the bottom left.
    func boxes(in image: CGImage, orientation: CGImagePropertyOrientation) -> [CGRect] {
        autoreleasepool {
            let request = self.request.init()
            do {
                try handler.init(cgImage: image, orientation: orientation, options: [:]).perform([request])
            } catch {
                Trace.log("faces: \(error)")
                return []
            }
            let results = unsafeBitCast(request, to: Request.self).results ?? []
            return results.map { unsafeBitCast($0 as AnyObject, to: Observation.self).boundingBox }
        }
    }
}

/// The faces of the photos around the one on screen (#105), found on their screen tiers in the background and kept by
/// file (`Version`: a file written again is searched again), for a few hundred files. Main thread.
///
/// A search waits for the pipeline to be idle (`ImagePipeline.runWhenIdle`: after the image on screen, its neighbours and
/// any full resolution, and after the image list's thumbnails unless these wait for the preview sweep, `deferred`), so it
/// never starts beside a decode (one that runs when the user moves on finishes, beside the next photo's decode), unless a
/// key asks for the faces of the photo on screen now.
public final class FaceIndex {
    public typealias Detect = @Sendable (DecodedImage) -> [CGRect]

    /// Files whose faces are kept; the oldest are forgotten beyond it.
    static let capacity = 512

    /// The file as listed; `id`: a rename (#125) may give its name to another one of the same size and date.
    private struct Version: Equatable {
        let stamp: FileStamp?
        let id: UInt64

        init(_ file: ImageFile) { (stamp, id) = (FileStamp(file), file.fileID) }
    }

    private struct Entry {
        let version: Version
        /// Nil while the search runs or waits.
        var faces: [CGRect]?
    }

    private let detect: Detect
    private var entries: [URL: Entry] = [:]
    /// `entries`' files, oldest first.
    private var order: [URL] = []
    /// The idle work of the searches that wait for the pipeline, by file.
    private var waiting: [URL: Int] = [:]

    /// The faces of `file` were found (main thread).
    public var onFound: ((ImageFile) -> Void)?

    public init(detect: @escaping Detect = { FaceDetector.faces(in: $0) }) {
        self.detect = detect
    }

    /// The faces of `file` as listed, as `FaceDetector` gives them; nil until they are found.
    public func faces(of file: ImageFile) -> [CGRect]? {
        guard let entry = entries[file.url], entry.version == Version(file) else { return nil }
        return entry.faces
    }

    /// Look for the faces of `file` in `image` (its screen tier, `ImagePipeline.faceTier(for:)`) once `pipeline` is idle,
    /// unless they are known or looked for already. `now`: at once, on a thread of its own (a key asks for them), also
    /// instead of a search that waits.
    public func find(_ file: ImageFile, in image: DecodedImage, pipeline: ImagePipeline, now: Bool = false) {
        let version = Version(file)
        if let entry = entries[file.url], entry.version == version {
            guard now, let ticket = waiting[file.url], pipeline.cancelWhenIdle(ticket) else { return }
            waiting[file.url] = nil
        } else if entries[file.url] == nil {
            order.append(file.url)
        } else if let ticket = waiting.removeValue(forKey: file.url) {
            // Another version of the file: the search of the one before is dropped (one that runs lands for nothing).
            pipeline.cancelWhenIdle(ticket)
        }
        let weak = WeakFaceIndex(self), detect = self.detect
        let search: @Sendable () -> Void = {
            let start = Trace.now()
            let faces = detect(image)
            let ms = Trace.ms(since: start)
            DispatchQueue.main.async { weak.index?.found(faces, of: file, version: version, ms: ms) }
        }
        entries[file.url] = Entry(version: version)
        if now {
            DispatchQueue.global(qos: .userInitiated).async(execute: search)
        } else {
            waiting[file.url] = pipeline.runWhenIdle(lane: .general, deferred: true, search)
        }
        forgetOldest(pipeline: pipeline)
    }

    /// Drop the searches still waiting for files other than `kept` (the user moved on, or skims); one that runs lands.
    public func cancel(except kept: Set<URL> = [], pipeline: ImagePipeline) {
        guard !waiting.isEmpty else { return }
        var dropped = false
        for (url, ticket) in waiting where !kept.contains(url) && pipeline.cancelWhenIdle(ticket) {
            waiting[url] = nil
            entries[url] = nil
            dropped = true
        }
        if dropped { order.removeAll { entries[$0] == nil } }
    }

    /// Searches waiting for the pipeline (tests).
    var waitingSearches: Int { waiting.count }

    private func found(_ faces: [CGRect], of file: ImageFile, version: Version, ms: Double) {
        guard var entry = entries[file.url], entry.version == version, entry.faces == nil else { return }
        waiting[file.url] = nil
        entry.faces = faces
        entries[file.url] = entry
        Trace.log("faces \(file.name): \(faces.count) in \(String(format: "%.1f", ms)) ms")
        onFound?(file)
    }

    private func forgetOldest(pipeline: ImagePipeline) {
        guard order.count > Self.capacity else { return }
        for url in order.prefix(order.count - Self.capacity) {
            entries[url] = nil
            if let ticket = waiting.removeValue(forKey: url) { pipeline.cancelWhenIdle(ticket) }
        }
        order.removeFirst(order.count - Self.capacity)
    }
}

/// The face index a search reports to, if it still exists.
private final class WeakFaceIndex: @unchecked Sendable {
    weak var index: FaceIndex?
    init(_ index: FaceIndex) { self.index = index }
}
