import Foundation

/// Decode-cost estimates per (format family, megapixel bucket, tier): an EWMA (weight 0.3) of measured
/// durations normalised by concurrency, seeded from the measurements in docs/DESIGN.md §2.
/// Main-thread only (written when results are delivered, read by the planner).
struct CostModel {
    enum Family: Int, CaseIterable {
        case jpeg, heic, avif, png, webp, tiff, gif, raw, other
        /// A camera RAW's full tier made from the full-size JPEG the camera embedded in it (#97): it costs about what a
        /// JPEG file of its size does, a fraction of the RAW decode (NEF 46 MP 126 instead of 576 ms), so the two are
        /// learnt apart (`ImagePipeline` files and estimates a RAW's full tier by its kind).
        case rawJPEG
    }

    /// EWMAs per (family, megapixel bucket −1…4, tier) and per (family, tier); NaN = nothing measured yet. Flat
    /// arrays: the planner asks for thousands of estimates per pass on large folders, a hashed key costs ~10× more.
    private static let buckets = 6
    private var ewma = [Double](repeating: .nan, count: Family.allCases.count * buckets * 3)
    private var familyEWMA = [Double](repeating: .nan, count: Family.allCases.count * 3)
    var alpha = 0.12
    /// Per camera RAW extension and megapixel bucket: whether the last full tier decoded from such a file came from a
    /// full-size JPEG in it (#97), for the files whose own full tier is not known yet (a folder of one camera's photos).
    private var fullSizeJPEGs: [RAWKind: Bool] = [:]

    /// A camera RAW's extension and megapixel bucket, from its file name (`URL.pathExtension` costs ~10 k instructions,
    /// this a few hundred), made once per file: the planner asks on every pass.
    struct RAWKind: Hashable {
        let ext: String
        let bucket: Int8

        init(name: String, megapixels: Double?) {
            ext = name.lastIndex(of: ".").map { name[name.index(after: $0)...].lowercased() } ?? ""
            bucket = CostModel.bucket(megapixels: megapixels)
        }
    }

    private static func index(_ family: Family, _ bucket: Int8, _ tier: Tier) -> Int {
        (family.rawValue * buckets + Int(bucket) + 1) * 3 + tier.rawValue
    }

    static let rawExtensions: Set<String> = [
        "arw", "cr2", "cr3", "crw", "nef", "nrw", "raf", "dng", "orf", "rw2", "pef", "srw", "3fr", "iiq",
        "erf", "mef", "mos", "mrw", "x3f", "rwl", "srf", "sr2", "kdc", "dcr",
    ]

    static func family(of url: URL) -> Family {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg", "jpe", "jfif", "jif": return .jpeg
        case "heic", "heif", "hif", "heics": return .heic
        case "avif", "avifs": return .avif
        case "png", "apng": return .png
        case "webp": return .webp
        case "tif", "tiff": return .tiff
        case "gif": return .gif
        case let ext where rawExtensions.contains(ext): return .raw
        default: return .other
        }
    }

    /// Seed costs (ms) for a 24 MP image: preview, screen, full (docs/DESIGN.md §2 measurements; previews assume an
    /// embedded thumbnail and are corrected by the first measurement).
    private static func seed(_ family: Family) -> (Double, Double, Double) {
        switch family {
        case .jpeg: return (4, 45, 50)
        case .heic: return (3, 35, 50)
        case .avif: return (48, 60, 70)
        case .png: return (150, 150, 150)  // own decoder, inflate-bound at every tier
        case .webp: return (303, 290, 290)
        case .tiff: return (23, 100, 150)
        case .gif: return (10, 20, 20)
        case .raw: return (25, 80, 500)
        case .other: return (50, 100, 200)
        case .rawJPEG: return (25, 80, 500)  // as the RAW decode: never estimated cheap before one was measured
        }
    }

    private static func bucket(megapixels: Double?) -> Int8 {
        guard let mp = megapixels else { return -1 }
        switch mp {
        case ..<13: return 0
        case ..<25: return 1
        case ..<37: return 2
        case ..<51: return 3
        default: return 4
        }
    }

    static func megapixels(_ info: ImageInfo?) -> Double? {
        guard let info, info.pixelWidth > 0, info.pixelHeight > 0 else { return nil }
        return Double(info.pixelWidth) * Double(info.pixelHeight) / 1e6
    }

    func estimate(url: URL, info: ImageInfo?, tier: Tier) -> Double {
        estimate(family: Self.family(of: url), megapixels: Self.megapixels(info), tier: tier)
    }

    func estimate(family: Family, megapixels mp: Double?, tier: Tier) -> Double {
        let measured = ewma[Self.index(family, Self.bucket(megapixels: mp), tier)]
        if !measured.isNaN { return measured }
        let familyWide = familyEWMA[family.rawValue * 3 + tier.rawValue]
        if !familyWide.isNaN { return familyWide }
        let seed = Self.seed(family)
        let base = tier == .preview ? seed.0 : tier == .screen ? seed.1 : seed.2
        // Embedded previews do not scale with the image; decodes do (roughly linearly in pixels).
        guard tier != .preview, let mp else { return base }
        return base * min(max(mp / 24, 0.25), 6)
    }

    /// Record a measured decode. `concurrency` = decodes running when it started (including itself).
    mutating func record(url: URL, info: ImageInfo?, tier: Tier, ms: Double, concurrency: Int) {
        record(family: Self.family(of: url), megapixels: Self.megapixels(info), tier: tier, ms: ms, concurrency: concurrency)
    }

    mutating func record(family: Family, megapixels: Double?, tier: Tier, ms: Double, concurrency: Int) {
        let normalised = ms / (1 + alpha * Double(max(0, concurrency - 1)))
        let i = Self.index(family, Self.bucket(megapixels: megapixels), tier)
        ewma[i] = ewma[i].isNaN ? normalised : 0.7 * ewma[i] + 0.3 * normalised
        let f = family.rawValue * 3 + tier.rawValue
        familyEWMA[f] = familyEWMA[f].isNaN ? normalised : 0.7 * familyEWMA[f] + 0.3 * normalised
    }

    /// The full tier of a camera RAW of `kind` came from a full-size JPEG in it (`holds`), or its RAW decode had to be
    /// (#97).
    mutating func noteFullSizeJPEG(_ holds: Bool, kind: RAWKind) {
        fullSizeJPEGs[kind] = holds
    }

    /// Whether the last full tier of a RAW of `kind` came from a full-size JPEG; nil: none decoded.
    func fullSizeJPEG(kind: RAWKind) -> Bool? {
        fullSizeJPEGs.isEmpty ? nil : fullSizeJPEGs[kind]
    }
}
