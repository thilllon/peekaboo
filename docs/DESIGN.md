# Peekaboo — design

Ultra-fast image viewer for macOS on Apple Silicon. This document records the decisions and the
measurements behind them (all measured on an M4 Pro, 48 GB, macOS 26.6, unless noted).
`docs/research.md` summarises the research; this file is what the code must implement.

## 1. Decisions

| Question | Decision | Evidence |
|---|---|---|
| Language | **Swift + AppKit + Metal + ImageIO**, plus libjpeg-turbo (C, static) | Both Swift and Rust compile through LLVM; every measured win comes from the decoder or the pipeline. HEIC hardware decode, camera RAW previews, HDR gain maps and AppKit integration exist only through Apple frameworks. AppKit init (~75–110 ms) dominates launch in both languages; dyld + Swift runtime ≈ 6 ms. |
| UI toolkit | Programmatic AppKit, no storyboards/nibs/SwiftUI | `NSApplication.shared` 35–48 ms, first window 31–46 ms (borderless 12 ms), menu 1–2 ms. |
| Display | Own Metal renderer on a raw `CAMetalLayer` | `CALayer.contents = CGImage` costs 58–323 ms of main-thread CPU per 24 MP image (colour conversion at commit). Metal: ~1 ms upload + < 3 ms draw. |
| Upload | Zero-copy: decode into a shared `MTLBuffer` / IOSurface, wrap as texture | `makeTexture` over the buffer: 0.014 ms. `replace(region:)` 7.6 ms. |
| Lifecycle | Stay resident after the last window closes | Re-open of a running app ≈ 65 ms (mostly `open`/LaunchServices) vs 230–250 ms cold. |
| Shaders | MSL source embedded in Swift, compiled at runtime on a background thread started in `main()` | Offline compiler absent. 1.1 ms with a warm OS shader cache, 31–42 ms (≤ 97 ms) on first compile; hidden behind AppKit init. |
| Oldest macOS | **14 (Sonoma)**, Apple Silicon. Newer APIs behind `#available` with the macOS 26 path unchanged (ISO gain-map probe 15+, `MTLCompileOptions.mathMode` 15+, EDR drawable tagging 26+); ImageIO's private surface SPI and its `kCGImageSurfaceFormatRequest` are `dlsym` lookups, and every route falls back to the public path without them; the runtime-compiled shaders (renderer, YCbCr converter) stay MSL 3.1; libjpeg-turbo built from its pinned release for 14.0 at `-O3` (`mise run deps`), whose own headers (TurboJPEG, and the libjpeg API of the early rendition) come from the same build; binaries record SDK 26.0 | Every strong import passes the SDK's macOS 14 availability annotations. On macOS 26 decode, pipeline, render and process-launch times are unchanged (same pixels), except libjpeg-turbo: Homebrew's bottle is `-Os`, upstream's Release `-O3` decodes progressive JPEGs 4–26 % faster (101 MP `.full` 795 → 587 ms; an `-Os` build of the same source measures as before). |

## 2. Decode paths (per format)

ImageIO facts that drive the routing:
- Baseline JPEG is decoded by the **hardware JPEG engines** (2 on M4 Pro) at every size tested — 24 / 50 / 60 MP in
  49.8 / 114 / 129 ms vs libjpeg-turbo 109 / 284 / 308 ms, and up to 101.5 MP / 65000 px wide through the IOSurface path
  (101.5 MP: 123 ms wall, 16 ms CPU). Progressive JPEGs never are; that is why the 101 MP and panorama corpus files
  (both progressive) take 0.7–1 s in ImageIO.
- `kCGImageSourceShouldCacheImmediately` decodes are **serialised process-wide** (flat 10.5 img/s at 1–12 threads); a lazy
  `CGImage` drawn into our own pre-faulted buffer in its native colour space scales to 33 img/s at 12 threads, and the
  private `CGImageSourceCreateIOSurfaceAtIndex` path also runs in parallel. Never share a `CGImageSource` across threads:
  it serialises (2.9–6.7× slower) and produced non-deterministic pixels in the thread-safety test. That private call returns a BGRA
  IOSurface (zero copy to Metal) and uses **both** HW engines: 24 MP at ~20 ms per image with 2 workers.
  It is resolved with `dlsym` and must fall back to the public path when missing.
- `CreateThumbnailAtIndex(Always, MaxPixelSize 3456)` is a **trap** for JPEG (131–144 ms for 24 MP, 3× a full
  HW decode: CPU resampling). Decode full or `SubsampleFactor 2` and scale on the GPU.
- Thumbnails with `MaxPixelSize` and *without* `…Always` return embedded previews: JPEG EXIF thumb 0.3–0.5 ms,
  HEIC thumbnail item ~2 ms, RAW: ARW 1616×1080 in 11 ms, RAF 4416×2944 in 34 ms, NEF full-size in 94 ms,
  ProRAW DNG 4032×3024 in 42 ms. **CR3 exposes no preview** (parse the ISO-BMFF container for the embedded JPEG).
- A RAW's file properties (`CGImageSourceCopyProperties`, 1.2–3.9 ms, nothing decoded) list its embedded JPEGs with their
  size, offset and length under `{raw}` › `Thumbnails` (undocumented, and not `kCGImagePropertyRawDictionary`, "{Raw}"; a
  DNG's preview is also among the file contents' `kCGImagePropertyThumbnailImages`): NEF 8256×5504, 1620×1080, 640×424;
  ARW 1616×1080, 160×120; RAF 4416×2944, 160×120; a CR3's renditions with a size of 0. Whether a RAW holds a full-size
  JPEG is known before anything is decoded.
- Progressive JPEG is never HW-decoded (24 MP: 310 ms), but `SubsampleFactor 8` takes a DC-only path: 32 ms.
- Baseline JPEG scale cliffs: `SubsampleFactor 4` is the cheapest reduced decode (24 MP 40 ms, 50–60 MP 90–101 ms);
  `SubsampleFactor 8` and thumbnails ≤ 1024 px are *slower* (they leave the hardware path).
- JPEG > HW limit (101 MP: 726 ms; 22705 px panorama: 1044 ms) falls back to single-threaded software.
- PNG (24 MP 300 ms) and WebP (lossy 320 ms, lossless 380 ms) have no fast path, and the subsample factor saves
  nothing (WebP ignores it; PNG still inflates and unfilters every row). PNG goes to our own decoder (below); WebP stays
  with ImageIO: libwebp itself, built from source with threads and scaling, is only 16–25 % faster on lossy and not at
  all on lossless (one token partition: parsing is serial), not worth 35k lines of parser that the OS patches for us.
  HEIC cost is independent of output size (always full decode, HW).
- HEIF orientation lives in `irot` / `imir`: ImageIO writes both those and the EXIF tag, reports the orientation from the
  transform properties (a libheif-style file with `irot` and EXIF 1 reports the `irot` value) and decodes stored pixels;
  embedded thumbnails come back rotated. All 8 orientations, with and without thumbnail items, match ImageIO's oriented
  thumbnail in every tier (tested end to end).
- The surface SPI's BGRA for HEIF / AVIF is ImageIO converting the decoder's YCbCr on the CPU. Its private
  `kCGImageSurfaceFormatRequest = '420f'` hands over the native bi-planar YCbCr instead (12 MP HEIC 10 vs 32 ms, 50 MP 22
  vs 83 ms, best of 5); 10-bit sources come out bi-planar anyway (`'xf20'`, 16-bit containers: 24 MP 7.5 ms; asking them
  for `'420f'` makes ImageIO convert on the CPU, 39 ms). Reduced decodes (`SubsampleFactor`) are CPU work too (12 MP /4
  30 ms; 10-bit 24 MP /2…/8 36–75 ms): decode at /1 and reduce on the GPU. Before, 10-bit images took the public path,
  which drew them into 8-bit BGRA on the CPU: 24 MP 115 ms (Display P3) to 212 ms (PQ).
- Those bi-planar surfaces are all tagged `IOSurfaceYCbCrMatrix = ITU_R_601_4`, but their pixels keep the file's matrix
  (`'420f'` requests convert only the range): the matrix comes from the primary item's `colr` `nclx` box, which ImageIO
  follows over the codec's own colour description (`HEIFColour`; BT.601 when absent). Converted as BT.601 against
  ImageIO's own RGB: a 10-bit BT.709 AVIF 41 dB (62 dB as BT.709), a BT.2020 one 40 dB (65 dB); a BT.709-labelled saturated
  green 40 levels off. Matrices the converter lacks (identity, YCgCo, ICtCp, …) keep ImageIO's conversion.
- PQ / HLG images (camera HIF, HDR AVIF) decoded by default keep PQ code values in a BT.2100 space: shown as SDR they were
  ~6× too dark. The SPI honours `kCGImageSourceDecodeToSDR` (ImageIO's tone-mapped SDR rendition, `'420f'`, Display P3,
  24 MP 15 ms). That rendition's YCbCr is BT.2020 whatever the source's matrix and primaries (as BT.601 a saturated HLG
  green came out 21 levels too bright).
- The first HEVC decode of a process waits for the hardware decoder: 62 ms wall (12 ms CPU) for a 16 px HEIC, then ~2 ms;
  it stays warm (45 s idle measured) and costs 3.4 MB.
- Default outputs are not BGRA (full decode = RGBX, thumbnails = XRGB); converting by drawing costs +62 ms per
  24 MP. **Never convert on the CPU**: `PixelLayout` + texture swizzle cover every native layout.
- Metadata (`CopyPropertiesAtIndex`) costs 0.07–0.6 ms (RAW 1.3–2.6 ms); creating a source does not read the file.

libjpeg-turbo (static, `CTurboJPEG`) on real 24–101 MP photos: 24 MP 109 ms, 60 MP 308 ms, 101 MP 641 ms;
DCT scaling saves only 10–20% on high-entropy files (Huffman-bound); 10 threads ≈ 40 images/s.

**Progressive JPEG — early rendition.** The refinement scans (successive approximation, Ah > 0) cost most of a
progressive decode yet only add the low bits of each coefficient: the first-pass scans (23–52 % of the bytes) decode
in a quarter to a seventh of the time. For the image on screen, the screen-tier decode starts a second libjpeg-turbo
decode of the file cut after its last first-pass scan (`pb_jpeg_first_pass_end`; block smoothing off) on another core
and hands it over as an approximate tier (`DecodedImage.isApproximate`) while the exact decode runs, unslowed:

| file (screen tier at 3456 px) | first pixel (DC preview) | early rendition | PSNR vs exact | exact |
|---|---|---|---|---|
| 24 MP 4:2:0 (mozjpeg) | 40 ms | 42 ms | 32.1 dB | 164 ms |
| 24 MP 4:4:4 | 36 ms | 76 ms | 35.5 dB | 300 ms |
| 101 MP 4:4:4 (1/2) | 0.3 ms (160 px EXIF thumb) | 94 ms | 51.9 dB | 682 ms |
| 22705 px panorama (1/4) | 0.2 ms (157 px EXIF thumb) | 146 ms | 49.8 dB | 933 ms |

(Measured with Homebrew's `-Os` libjpeg-turbo. With the `-O3` build from `mise run deps` the exact tiers of these files
decode 6–25 % faster (101 MP 717 → 539 ms) and the early renditions keep their PSNR to 0.01 dB; they land as early or
up to 5 ms sooner, except the 101 MP one, 5 ms later beside its exact decode (92 → 98 ms; alone 94 → 96 ms: `-O3` code
for its first-pass path, an `-Os` build of the same source takes 93 ms).)

Rejected (measured, docs/research.md): libjpeg buffered-image mode in the same decode (same early time, exact +10 %),
also skipping only the luma refinements (+1.4–4 dB for 2–4× the time), `TJPARAM_FASTUPSAMPLE`/`FASTDCT` for the
screen tier (24 MP 4:2:0: −18 % but 38 dB at 100 %, which is that tier), decoding independent scan chains in
parallel (the luma chain is ≥ 55 % of the work: ≤ 1.4×, needs libjpeg internals).

**PNG — own decoder** (`Sources/CPeekabooDecode/png.c`): truecolour and palette images, 8 and 16 bits, not
interlaced. The system zlib (as fast as libdeflate here: 127 vs 115 ms for 24 MP, Wuffs 152 ms) inflates on a second
thread into a ring of rows while the calling thread unfilters (branchless scalar Paeth: 62 ms for 24 MP; libpng-style
NEON 89 ms, branchy 151 ms) and writes RGBA, box-filtered /2–/8 for reduced tiers (premultiplied when there is alpha).
24 MP: 143–154 ms at every tier vs ImageIO 303–334 ms (12 MP: 63 vs 118–155 ms), with ImageIO's sample values
(tests compare every colour type, depth, filter type and tRNS form; the corpus files are identical) and ImageIO's colour
space. The target builds at `-O3`: SwiftPM's release default `-Os` leaves the unfilter's per-byte loops rolled
(24 MP 158–167 ms). Grayscale (ImageIO's gray colour space and converting draw), Adam7, APNG (its animation is
ImageIO's, below) and malformed files go to ImageIO, and so do values the format leaves undefined, where ImageIO has its
own answer: an 8-bit colour key above 255, palette indices past the palette. 16-bit PQ / HLG PNGs (a BT.2100 profile)
take ImageIO's tone-mapped SDR rendition like PQ / HLG HEIF: the decoder would hand over their code values.

| Source | `.preview` (≤ 512 px) | `.screen` | `.full` |
|---|---|---|---|
| JPEG baseline ≤ HW limit | embedded EXIF/MPF thumb if present (0.2–1 ms); else `Subsample 4` (24 MP 40 ms) — never 8 | `Subsample 2` when W/2 ≥ screen (24 MP 44.6 ms), else full | HW: IOSurface path or lazy decode drawn into own buffer (49.8 ms @ 24 MP) |
| JPEG progressive | `Subsample 8` (DC-only, 32 ms @ 24 MP, 88 ms @ 101 MP) | libjpeg-turbo, DCT scale covering the screen (24 MP: full size, 300 ms); on screen the first-pass rendition first (76 ms) | libjpeg-turbo (290 ms @ 24 MP); when zoomed, the same early rendition |
| JPEG baseline > 102 MP | embedded thumb, else `Subsample 4` | libjpeg-turbo, DCT scale covering the screen | libjpeg-turbo (tiles above 16384 px) |
| HEIC / HEIF / AVIF | embedded thumbnail item (~2 ms); else native YCbCr at /1 reduced on the GPU (/≤8) | native YCbCr (SPI `'420f'`; 10-bit `'xf20'`; PQ / HLG: the SDR rendition) at /1 → one Metal pass, reduced to cover the screen → `bgra8` / `bgr10a2` | same, unreduced |
| Camera RAW | embedded preview, thumbnail without `Always` (ARW 15, RAF 19, NEF 43 ms); CR3 via own BMFF parse | embedded preview at screen size if it covers the screen (RAF 70, NEF 93 ms), else RAW decode in the background | on zoom or `j`, and after a pause when estimated ≤ 150 ms by its kind (below): the full-size embedded JPEG when the file has one (NEF 46 MP 126 ms instead of 576 ms, ProRAW DNG 76 instead of 175 ms; a CR3's track-1 JPEG on the IOSurface path), else, or when asked (`view.raw`, `[decode] embedded_jpeg = false`), RAW decode (RAF 26 MP 470 ms … ARW 61 MP 1027 ms) |
| PNG (RGB, RGBA, palette; not interlaced) | own decoder, box filter /8 (24 MP 143 ms) | own decoder, box filter covering the screen (24 MP 143 ms) | own decoder (16-bit stays 16-bit; 24 MP 145–154 ms) |
| WebP / TIFF / GIF / JXL / PSD / EXR, other PNG (grayscale, Adam7, APNG, PQ / HLG) | thumbnail ≤ 512 (TIFF 23, AVIF 48, WebP 350 ms) | IOSurface SPI /n (lazy draw as fallback) | IOSurface SPI (lazy draw as fallback) |

An embedded MPF preview without an end-of-image marker (a length in the index that is too short, bytes never written) is not
used: ImageIO makes a picture of it that is gray from there on. What ImageIO hands over in a layout the renderer cannot
sample (CMYK, grayscale, 32-bit floats) is drawn into 8-bit BGRA (`NativeImage.convert`), in Display P3 where its RGB
space has an extended range, which has no 8-bit bitmap; half floats stay as they are. A pooled buffer is cleared before a
draw (24 MP: 0.5 ms, 0.8 of 650 ms in HDR): ImageIO draws nothing where a file is cut short, and the photo decoded before
would show there. Of a HEIC, an AVIF or a JPEG XL cut short it draws nothing at all, and Core Graphics does not say so: the
draw looks whether the buffer's first bytes are still those it put there (`NativeImage.fill`), and then that photo cannot be
decoded, instead of being black. A grayscale JPEG goes to the lazy draw at once: its IOSurface has one channel, which nothing
reads (24 MP: screen tier 33 instead of 52 ms). The other fast paths (a HEIC's surface, libjpeg-turbo) hand over the samples of
a gray image unconverted, also of one whose profile has another curve than sRGB's (gamma 1.8, linear): `GrayTones` converts
these, in the pass that converts a HEIC's YCbCr (at no cost) or by a table (progressive JPEG, HEIC with alpha: 2 ms at 24 MP).
Of a gray HEIC that pass reads luma alone (`YCbCrConverter.Colors.gray`): the chroma that ImageIO gives one of 10 bits is wrong
where it is white. The surface of an 8-bit TIFF with premultiplied alpha holds it straight, whatever the lazy image
says (`traits`).

HDR (gain-map HEIC/JPEG, PQ / HLG HEIF and PNG) with `[decode] hdr` on (Settings › Performance; `PEEKABOO_HDR=1` forces it;
off by default, 10–15× the SDR decode): `kCGImageSourceDecodeRequest = DecodeToHDR` (half-float, extended-linear Display P3),
displayed through the EDR path of the renderer. SDR otherwise (PQ / HLG: ImageIO's SDR rendition). Switching it decodes those
images again (`ImagePipeline.redecode(where:)`, `ImageInfo.hasHDRRendition`); the one on screen swaps in place.

One photo in the other range (`view.hdr`, #130): `ImagePipeline.switchRange` decodes the photo on screen again in HDR, or in
SDR with the setting on. The choice is part of the decode's key (`JobKey.hdr`), so no other decode sees it, running at the
same moment or not, and an SDR and an HDR decode of one tier are two jobs. Its tiers are held beside the photo's slot, not
in it: the slot keeps what the way back, a thumbnail and the face search take. One at a time, once the photo's own sharp
tier is there: the screen tier, or the full tier alone where the view shows more than a screen tier holds (a screen tier
would blur what is on screen: one that lands after the view was zoomed in over the photo's own full tier is dropped), in HDR
on the general lane: it is ~0.7 s of one core for 24 MP, no engine's work. The photo's own full tier follows the HDR one, for
the way back. They count against the budgets, and leaving the photo, the key again, a decode that fails, a new version of the
file (written in place, or listed after a rename over it) and a change of the setting free them, to the system and not to the
pool; so does a decode that lands after that. The renderer draws the image without a place among its prepared ones
(`setImage(_:key:kept:)`), so the neighbours and the photo's own tier stay ready, and one of its own that lands meanwhile is
prepared. An HDR image that an SDR one takes the place of is drawn until the pyramid level the view reads of that one is
built, as any previous tier, and the layer stays in HDR as long (`updateDynamicRange`): in an SDR layer it would be cut off
at white. Off, a step only asks whether there is a switch.

A camera RAW's full tier (#97) is the full-size JPEG the camera embedded when the file has one (`[decode] embedded_jpeg`,
on by default): the decode lane decides, from the file properties (above) or a CR3's container, and decodes it as the
RAW's lower tiers decode the same JPEG (ImageIO's embedded thumbnail at native size; a CR3's track 1 on the IOSurface
path), else the RAW; with `fromRAW` (the job's flag) always the RAW. Every RAW tier says what it was made from
(`DecodedImage.rawSource`: the JPEG, the RAW asked for, or the RAW because no JPEG covers the tier). The pipeline holds a
switch per file (`view.raw`, `ImagePipeline.setDecodesRAW`; else the setting) and counts a full tier as cached only in the
kind the switch asks for, also where the screen tier is the full-size JPEG (a RAW smaller than the screen): the other
kind stays on screen until the replacement lands (same geometry, swapped in place), one of the other kind that lands
late is dropped, and a RAW without a full-size JPEG keeps its one full tier both ways (`j` on one, once a `.rawOnly` tier
told, says so and decodes nothing). The view asks for the full tier of the kind the switch asks for wherever the line
below names it, at 100 % and beyond, and when zoomed in. At 100 % and beyond the HUD line of a RAW names what is on
screen, `JPEG` (the camera's: its preview, magnified, while the full tier decodes, then the full-size one) or `RAW`. It
follows from the pixels and the zoom the line shows anyway, so the lines drawn ahead for the neighbours have it, a step
swaps it in, and a full tier of the kind on screen lands without a new line: stepping through NEFs at 100 %, the traced
main thread does the same per photo as without the label (a swapped-in line, two frames, two pyramids, five plans), and
an ARW's step retires the same instructions (587 k vs 588 k in `perform`). A NEF's or DNG's retires 35–51 k more
(561 vs 526 k, 574 vs 523 k: 7–10 %), not with `embedded_jpeg = false` (519.5 vs 519.9 k): they come with the JPEG full
tier, not the label. The same work runs at lower clocks after a light JPEG decode than after a heavy RAW decode (the same
screen-tier pyramid: 6.8 ms of GPU instead of 1.6), so a step that starts on a performance core can take longer without
doing more. A line that changes when the full tier lands is drawn off the main thread and shown by a present-only frame:
only a RAF (its screen tier is a JPEG, its full tier a RAW), an HDR PQ CR3 (an HEVC screen tier, no label) and a photo
whose RAW decode is asked for take it (a NEF step at 100 % with `embedded_jpeg = false`: 5.05 M instructions of main
thread instead of 4.54 M).

A full-size JPEG costs about what a JPEG file of its size does (NEF 46 MP 126 ms), the RAW decode 4–8× more, so the
cost model learns the two apart (`CostModel.Family.rawJPEG`) and estimates a RAW's full tier by the kind it is expected
to be (`ImagePipeline.expectsFullSizeJPEG`): the RAW decode while the switch asks for it, when a tier of the file was a
RAW decode for want of a JPEG or came from another rendition (an ARW, an HDR PQ CR3), and as long as nothing tells; the
JPEG once the file's own full tier, or before that the last full tier of a RAW of its extension and size, came from one.
The speculative full tier of a pause (estimated ≤ 150 ms) therefore takes a ProRAW DNG at fit once a DNG has been seen
at 100 % (its JPEG: 76 ms), a NEF only while its JPEG measures under 150 ms (144–152 ms in the viewer), and never an
ARW, a RAF or an HDR PQ CR3 on the strength of another file's JPEG. Measured on 14 DNGs at fit after one look at 100 %,
stepping every 2 s: every photo got its full tier 1.6 s into the pause, for 1.0 M instructions more of main thread per
photo (5.06 M instead of 4.07 M) and 0.5 GB more resident at the end (1.38 GB instead of 0.92 GB; full tiers stay up to
their budget), while the next step's first frame came as fast (0.69 instead of 0.79 ms on efficiency cores).

`main()` decodes a 16 px HEIC (`HEVCWarmUp`) while AppKit starts, at utility QoS, queued by the userInitiated thread
that builds `FolderScanner.supportedExtensions` once that is done (ImageIO's one-time setup has run at userInitiated by
then, so no decode waits for it on the slower thread). A HEIC opened at launch decodes warm: process start → first
committed frame of a 12 MP HEIC 159–163 → 109–110 ms (50 MP 184 → 133 ms), JPEG launches unchanged (24 MP whose first
tier is its EXIF thumbnail 125.2 vs 126.8 ms, 24 MP 4:2:0 106.9 vs 105.4 ms); medians of 8 interleaved runs, commit
times. The same block at userInitiated: 113–122 ms (50 MP 144 ms). Started only after the folder listing when the
folder holds HEIF, it keeps none of the gain (159 ms): the first decode already waits for the hardware decoder then.

## 3. Pipeline — predictive prefetch & tiered cache ("P4")

Validated with a discrete-event simulator (6 navigation traces × 4 cost profiles): prefetch hit 94% (the rest are
random jumps), stale frames 0–1% (87% without prefetch, 14% with fixed ahead-2), first pixel 4–11 ms, cold
time-to-sharp equal to no-prefetch.

- **Navigation model**: cursor, direction, EMA of inter-navigation interval (weight 0.5, clamp 2 s; jumps reset to 1 s),
  `I_eff = max(EMA, now − neighboursSince)`, A/B toggle detection. `neighboursSince` is the last navigation, or the later
  change of the set (a filter, a batch, an import, another order) that brought other photos next to the one on screen, which
  stayed: they are planned as after a step there. A look longer than the 2.5 s screen horizon is a **rest** (#262): longer
  than any rhythm the EMA holds, it says nothing of when the next step comes, so `I_eff` is then 800 ms
  (`PrefetchTuning.restIntervalMs`) for as long as it takes.
- **ETA** of image *j*: ahead `dist·I_eff`; behind `dist·max(I_eff, 300 ms) + 600 ms`; A/B partner `I_eff` (pinned).
- **Windows**: `.screen` ahead `clamp(2 + ⌈250/I_eff⌉, 2, 12)`, behind 2; `.preview` ahead `clamp(4 + ⌈1000/I_eff⌉, 4, 48)`, behind 4.
  Earliest deadline first; a preview runs just before the screen tier of the same image. Candidates past the horizons
  (ETA 2.5 s for `.screen`, 1.5 s for `.preview`) are not planned: a look thins the windows out until, at its rest, they
  are the screen tiers 3 ahead and 2 behind and the previews beside the image. So what a look left undecoded (a slow card,
  a neighbour copied in meanwhile, a memory-pressure trim) is there for the step that ends it. At rest the screen tiers
  past the next image's come one after another, each once no decode runs, and so does their read-ahead, which waits for the
  image on screen to be sharp: all at once, they shared a volume of 10 MB/s (simulated, no read-ahead) with a step to the
  one after the next, which was sharp after 3.6 s instead of 1.7. A plan follows as the rest begins only when something is
  missing, and once the windows are decoded nothing plans, wakes or decodes.
- **Skimming** (`I_eff < 120 ms`): show previews only; the screen tier of the visible image waits for a dwell of
  `clamp(1.5·EMA, 40, 120) ms`. Skip a screen-tier prefetch that cannot finish before the user passes the image, and
  one of an image already passed unless it is short (≤ 150 ms with every lane busy: hardware JPEG and HEIC decodes):
  its reversal ETA makes any decode look feasible, but a progressive JPEG or PNG decode started for every image passed
  fills the lanes and still runs beside the decode of the image the user stops on.
- **Cost model**: EWMA of measured decode times per (format family by extension, megapixel bucket, tier),
  normalised by concurrency, seeded from §2. Baseline and progressive JPEGs share a family: told apart, the exact
  progressive estimate (×1.6 for all lanes busy in the feasibility test) stopped prefetches that do land in time in
  mixed folders (docs/research.md, "Skimming past progressive JPEGs"). A camera RAW's full tier from its full-size
  JPEG is a family of its own, 4–8× cheaper than its RAW decode, and a RAW's full tier is estimated by the kind it is
  expected to be (§2, #97).
- **Foreground gate**: while the visible image's decode is queued or running, no new prefetch starts.
- **Lanes**: 6 decode lanes (one reserved for the visible image), routed by decode path (HW JPEG engine: ≤ 2 in flight;
  CPU/libjpeg-turbo; ImageIO other). 4 background lanes (QoS utility → E-cores) for the folder-wide preview sweep,
  paused while skimming, and one more for the metadata sweep, which reads only while nothing else runs (below).
  Generation counters cancel queued work instantly; running decodes cannot be aborted.
- **Retention by ETA, not LRU**. Budgets for 48 GB: screen tier 2 GB (keep ETA ≤ 5 s or ±3), preview 256 MB
  (±64), full 1 GB (current + A/B partner, and in compare mode the other panes' as far as it holds them). Memory pressure: `.warning` drops far tiers and halves budgets for 60 s
  (the sweeps pause; its end plans again, without a step); `.critical` keeps only the current image and nearby previews.
  What the budgets or a trim let go of while the user rests is not planned again on the same grounds
  (`ImagePipeline.Grounds`: the image, the photos next to it, the budgets), nor is anything farther: budgets that hold less
  than the windows would else decode, evict and decode the same images in turns for as long as the look takes, as they do in
  its first 2.5 s (3 screen tiers of budget, 15 ms a decode: about 60 decodes in them, then one more however long it is).
  The same marks while the user moves cost hits (3 tiers, looks of 0.2 to 2 s: 79 of 84 instead of 83). `PixelBufferPool`
  recycles buffers.
- **The cache follows the files, not the browsing set** (#149). A file that leaves the set with pixels (a filter or the
  picks-only view begins, changes or ends, a photo leaves a filtered set, a removal) keeps its slot set aside: when it
  comes back (`setFiles`: the same URL and file ID, the same size and date) it has its tiers, metadata and lanes again.
  So the picks-only view that ends on the photo it began on finds the photos decoded around that photo still decoded,
  and the next photo is a cache hit instead of a ~70 ms decode; ended on another pick, it leaves the user among photos
  it never decoded, as before. What is set aside counts against the same budgets and goes first, before any tier of a
  file of the set (the oldest change first, and of one change the files farthest from the photo on screen); the sweep
  counts its previews as room, memory pressure drops it all, and another folder or set (`settingAside: false`) keeps
  none of it. A file still being written when it left (a copy in progress) comes back unsettled and is rechecked at
  once: its recheck went while it was set aside. So is one that was gone when it was to be decoded, or went meanwhile
  (another app deletes a photo and writes it anew, #238), with the next listing and when it is reached: what failed then
  tells nothing of the file that is there now. On screen it is also looked at 500 ms after it failed, and after a listing
  that finds nothing new. A photo whose RAW or JPEG was chosen (`view.raw`) keeps that choice the same way, also without pixels.
  The slots of the files that held pixels, a few hundred at most: setting them aside and taking them back are a sort and a
  name lookup each. Evictions take them from the front, and
  the entries they leave without pixels stay in place until they are half: taken out one by one, each would move
  every entry after it (the sweep's landings, whose previews take the place of those set aside, empty one each).
- **Persistent cache**: none of our own (disk is scarce). The QuickLook thumbnail cache (`QLThumbnailGenerator`)
  answers in ~1.2 ms for previously seen files across launches: use it for the preview sweep and race it against the
  own preview decode. A thumbnail that is black all over counts as none: macOS makes such of a CR3 with HDR PQ previews
  (#253). Re-evaluated for the slow formats: with PNG at ~150 ms and the progressive early rendition at
  40–150 ms, a disk cache of screen renditions (~25 MB each) would only shorten revisits, never a first view.
- **Early renditions**: a screen or full decode may hand over an approximate version of its tier (progressive JPEG
  first passes) through a `PartialSink`; the scheduler asks whether it is still wanted (the current image's screen
  tier until it is sharp, its full tier once requested), the pipeline shows it and never caches it, and the exact tier
  of the same decode replaces it. Prefetch decodes never make one. A rendition of another version of the file than
  the listed one is dropped; the file the app opens is decoded before its folder is listed, so the worker's `stat`
  before the decode is what is compared.
- **Folder**: `getattrlistbulk` (10k entries with metadata in 8 ms) and a precomputed natural-sort key (7 ms for
  10k names; `localizedStandardCompare` 30 ms). Watch the directory with a `DispatchSource` (0.2–0.6 ms latency).
  A change lists it again on a utility thread, which also compares the listing with the browsing set as it was when
  the listing began (`Rescan`, 0.6 ms for 10k files; a set of several compares the folders it listed): the main thread
  takes nothing when the set already reflects it, as for the app's own moves, trashes and undos, whose folder events
  cost it ~1 µs (comparing there cost 7 ms for 5k files, 13 ms for 10k), else the new set (1.4 ms for 10k: the
  pipeline's `setFiles`, the HUD). A file action during the listing makes it stale: it lists again. A batch of many
  files (every reject, its undo) holds the rescans until it ends, then lists the folder once.
  A folder that another app fills (an import, #131) is listed at a pace (`RescanPace`), and so are the folders of a set and
  those of a tree: the first changes at once, up to three listings, then one every 2 s on average, and only at a pause, 0.5 s
  (`quietTime`) after the last step. Three, because what a hand does in Finder comes one by one: up to five changes a second
  apart show as fast as before, the later ones of a longer row up to a second later.
  Somebody who never pauses (a key held, a slideshow of half a second) gets them after 10 s, or at once within 10 photos of the
  end, in a turn of its own right after a step, when the next one is farthest. What asks for a listing itself (the end of a
  batch, a folder that may be read now, another order) gets it at once. So does what an `exec:` command did, which only the
  folder tells: the pace starts anew as the command begins and as it ends, and for 2 s from there (`ownTime`) nothing waits for a
  pause, as the next key may be meant for the photo that comes then. `FolderWatcher` waits for 50 ms without an event, and
  reports a folder that never rests once a second all the same, and at once when such a command has ended (`reportNow`).
  Each listing goes on where the ones before were: the pipeline keeps what is decoded, the metadata sweep what it has read, and
  a read of the tags runs to its end before the one for the photos that came since begins (`readNewPicks`; on a server it takes
  longer than the 2 s between two listings, and would begin again with each). In the order of capture a photo that came gets its
  place once its time is read, at the same pace. A photo written less than 2 s before the listing (`settleMs`) may still be
  written, and no event tells of its end: the folder is listed once more after that time (`lookAgain`), or the last photo of all
  would keep the size, the time and the small picture of a part. One that is still being written then is looked at again, after
  five looks in a row each time 2 s later than the time before, until something else changes in the folder: a program may write
  its picture anew for as long as it runs. These listings of the viewer's own (`RescanPace.followUp`) wait like the others but do
  not count: a photo every few seconds shows at once, though each brings two or three listings.
- `F_RDADVISE` read-ahead when a file enters a prefetch window.
- **Metadata sweep** (#168): the capture metadata of the whole browsing set (`CaptureMetadata`: `DateTimeOriginal` with
  `SubSecTimeOriginal` and `OffsetTimeOriginal`; the rating, `xmp:Rating` as ImageIO reports it in IPTC `StarRating`,
  the in-camera ratings of Canon, Nikon and Sony bodies included; `SubjectArea` / `SubjectLocation`, all ImageIO exposes
  of the AF point; make, model and serial number) for bursts by capture-time gaps (#106), in-camera and XMP ratings
  (#108), the AF point (#117) and the capture-time order with a clock offset per camera (#119), into a `CaptureIndex`
  value keyed by file version (`FileStamp`). One thread of its own (QoS utility; at QoS background the same reads take
  5–7× as long), one file at a time from its properties (`CGImageSourceCopyPropertiesAtIndex`, no pixels, nothing
  cached), cold from the internal SSD: RAW 1.5–2.7 ms a file (48–750 KB read; 1.1–2.5 ms warm), HEIC 0.8–0.9 ms (128 KB),
  JPEG 0.3–2.7 ms (32–128 KB); a folder of 5,000 RAW files takes 14.4 s cold and 9.3 s warm (HEIC 4.1 and 2.9 s, JPEG
  6.9 and 5.9 s), and the main thread 0.1–0.6 ms in all (7–30 batches, none over 0.08 ms). Of the first image: asking a
  RAW file for its primary image (`CGImageSourceGetPrimaryImageIndex`, which the decoder's probe does) makes ImageIO
  read its embedded previews, 0.5–14 MB a file cold (a CR3 14 MB and 23 ms), so only HEIF asks. It reads only while the
  decode scheduler has nothing at all queued or running (prefetch, the preview sweep, idle work; asked before every
  file), the user does not skim, the image on screen is sharp (or cannot be), the window is open and the viewer's tag
  read is done: it never delays a decode, a prefetch or the tag read (a file being read when that changes finishes: 3 ms
  at most). The viewer hands it the browsing set once the tags are read (the whole folder while a filter is on), so
  nothing runs before the first frame; its thread starts the first time the image on screen is sharp. A file a decode
  probed is not read again (the worker hands the probe's `ImageInfo.capture` over), nor one known from a set given
  before and unchanged (a rescan, a filter): only new and changed files are read; another folder's are let go. Until a
  changed file is read, what the version before said decides its place in a capture-time order and its burst, and nothing
  else (`CaptureIndex.lastMetadata`): saved again in another app, it does not go to the timeline's end and back. Results
  reach the main thread as a new `CaptureIndex` at most every 0.5 s, when a set is given and when a pass ends, never per
  file: the main thread swaps a value (the index it replaces is freed off it). Navigation does not pay for it: the
  self-test's steps (40 at 3 Hz, 20 at 30 Hz) through a 5,000-file folder of fresh clones while it reads all along
  (~2,100 files in 17 s, 28 batches), interleaved with runs without it, take 0.21 ms of main thread per step (median of
  runs; 0.22 ms without), 2.0 ms of main-thread CPU from one step to the next (2.1 ms without), no step is stale and the
  hit rate is 96 % (95 % without); a batch costs the main thread 20–80 µs, in a turn of its own. From the start of a
  rename (#125) until the set has the new names it reads nothing, and a file that is gone gets no entry: an empty one
  would follow the photo to its new name and leave it without a capture time.
- **XMP ratings** (#108, `[rating] xmp`, off by default): a file's own rating joins its marks (`CullMarks.fileRating`,
  in the 16 bytes the marks already took), and counts, filters and shows (`★★★★ XMP`, `★★★★ in file`) wherever a
  Finder tag's rating would when the file has none; a Finder tag's rating wins. A proprietary RAW's sidecar
  (`<stem>.xmp`, not DNG's, which keeps XMP inside) is read with the folder's tag read, off the main thread: one `open`
  per RAW, ~2 µs when it has none, and a byte scan for `xmp:Rating` (µs; ImageIO's XMP parse is 0.13–0.3 ms a file).
  The camera's rating comes from the metadata sweep: each batch carries the ratings it found or found changed
  (`CapturedRating`; in the first batch of a set, every rated file of it), and the main thread sets only those files'
  marks, unless a sidecar's rating is there, which Lightroom reads instead; with a filter on, the filtered set is rebuilt
  once per batch at most, when a photo joins or leaves it. A batch of more than 256 ratings (a pass's first, after a
  rescan: every rated file, which the marks mostly hold already) is compared with a copy of the marks off the main
  thread, which then takes only what changed. Writing: a mark on a proprietary RAW, or on a RAW+JPEG pair
  (its RAW's sidecar), also goes to its sidecar on one serial utility queue for every window, through ImageIO's XMP
  parser and serializer, so the develop settings and everything else in it stay (`xmp:Rating`, `xmp:Label` with the
  colour's English name, `xmpDM:pick` 1 / −1, removed when unflagged); a uniquely named hidden file (`O_EXCL`) renamed
  over it, never the RAW, never an original; a quit waits for the queue (3 s at most). A sidecar it makes holds a
  rating (the RAW's own, `CaptureMetadata.read`, 1.5–2.7 ms once per sidecar made). Each write returns what it
  replaced, which the undo writes back (`FileActions` keeps a step per tagged file, matched to the Finder tag change
  undone), and its rating after it, which joins the file's marks. A sidecar it makes joins the photo's companions in
  place (`ImagePipeline.updateCompanions`, O(1), no new revision: the HUD would draw the neighbours' lines again), as a
  listing would fold it in. A sidecar ImageIO cannot parse is
  left as it is (a toast says so). The rename changes the folder, whose vnode watcher would list it again: the write is
  announced as it is queued (`FolderWatcher.ownChangeBegins`) and reported with the folder's modification times right
  before and after it (`ownChange(from:left:)`); a burst that holds such writes calls nothing when each found the folder
  at the time the watcher last accounted for and the folder is still as the last one left it. Another app's change
  before a write in the same burst, between two, or after them is listed; only one made during the write's
  millisecond is not. A tree's FSEvents stream drops the paths of the sidecars the app has just written
  (`TreeWatcher.expectOwnWrite`, 10 s); another app's `.xmp` lists its folder, which folds it into the companions.

## 4. Renderer — PPR (Peekaboo Progressive Resampler)

Every stage draws in one image coordinate system (full-resolution, oriented pixels), so better pixels never shift
the picture. Quality matches a float64 direct Lanczos-3 resample at 48–74 dB PSNR (SSIM ≥ 0.9996); naive bilinear
viewers score 21–26 dB and alias 10–25× more.

- **Stage 0** (any preview): 4-fetch cubic B-spline upscale — soft, never blocky or ringing (0.62 ms).
- **Stage 1** (screen tier): treated as pyramid level *k* of the full image.
- **Stage 2** (full): level 0 as `rgba8Unorm_srgb` (free linearisation), levels ≥ 1 in `rgba16Float` linear light built by
  separable 2× decimation with a 12-tap Lanczos-3 (6.4 ms for 24 MP, split into ≤ 2 ms chunks). Do not use
  `generateMipmaps` (box filter, misaligned on odd sizes).
- **Per frame** (reduction f): level `L = ⌊log2 f⌋`, residual `r = f/2^L ∈ [1,2)` resampled by Lanczos-3 stretched by *r*
  (≤ 13 taps/axis, separable, per-row/column weight tables) → **constant cost ≤ 2.7–3.1 ms at 3456×2234**.
  `[view] resample_filter` picks the residual kernel (#114): Lanczos-3, crisp (Magic Kernel Sharp 2013, radius 2.5) or
  soft (Mitchell–Netravali, radius 2), each with `sharpness` (kernel width × 1 − 0.05·s, s ∈ [−2, 2]) and
  `anti_ringing`. A 24 MP photo at fit, GPU per settle frame: 3.13 ms (Lanczos-3), 2.82 (crisp), 2.66 (soft); 3.28,
  2.97 and 2.66 at sharpness −2 (`peekaboo-bench render`). Magic Kernel Sharp 2021 (radius 4.5, ≤ 19 taps) took 3.86 ms
  (4.15 at −2), over the 3.5 ms budget, and was removed.
  Shrinking in linear light with anti-ringing 0.5; enlarging in sigmoidal light (centre 0.75, slope 6.5) with
  anti-ringing 0.6; exactly 100 % with integer offset = exact copy (a zoom of 100 % or a fit at 100 % of the
  full-resolution tier snaps a half-pixel offset, edges included, so an odd-sized photo centred is one too); ≥ 400 % sharp-bilinear (+ pixel grid at a zoom
  ≥ 800 % of the full-resolution tier, never at fit or fill, `[view] pixel_grid`, on by default: a few ALU operations in
  the same present pass, 0.719 ms per 3456×2234 frame with or without it).
- **Interaction**: during pinch/zoom animation draw trilinear over the HQ pyramid (0.3–1.2 ms); **90 ms after the
  gesture settles re-rasterise once** with the HQ kernel into a canvas; panning at fixed zoom reuses the canvas.
  Neighbours get pre-rendered fit canvases (all three prepared ones, ±1 and +2), so next/prev is a ~0.4 ms present,
  a step back too, at either fit (`ZoomMode.fit`, or `.shrinkToFit` for `[view] fit = "shrink"`: `min(fit, 1)`, so a
  photo smaller than the view opens as the exact 1:1 copy and needs no canvas, 0.24–0.37 ms for its first frame at
  3456×2234 where an HQ canvas took 0.7–1.0 ms); each is the drawable's size in `rgba16Float` (7 MB at 1280×730, 155 MB at 6016×3384), released
  under memory pressure and when the window closes.
- **Colour**: working space linear Display P3; source → working conversion on the GPU (3×3 matrix + transfer function),
  never on the CPU. SDR: `bgra8Unorm` drawable tagged Display P3, sRGB-curve encode + TPDF ±1 LSB dither in the present
  pass. HDR/EDR: `rgba16Float` + `extendedLinearDisplayP3`, macOS 26 `preferredDynamicRange` + `contentsHeadroom`
  (macOS 14–15: `wantsExtendedDynamicRangeContent`).
- **Tiling** above 16384 px (Apple9 limit, verified): level-0 tiles with an 8 px apron, visible tiles first.
- **Pacing**: event-driven immediate render for discrete actions; a `CADisplayLink` only while animating;
  one drawable per refresh.
- **Inspection overlays** (#116, `opt+h` histogram, `opt+c` clipping, `opt+f` focus peaking, `opt+e` exposure boost):
  computed on the GPU from the frame on screen, never from the file. All off, a frame is encoded exactly as before (one
  present pass, no texture, no buffer); their shaders are a library of their own (`InspectShaders`), compiled the first
  time one is on, on a utility thread (frames draw without them until then; every renderer that asked meanwhile, each
  compare pane and window, is redrawn when they are made), so launch compiles what it did. While one is on and an
  image is shown, the present pass draws the frame it would draw into a texture of the drawable's format (SDR: its
  8 bits, encoded and dithered as on screen; EDR: linear `rgba16Float`), which only grows, in steps of 256 px, so a
  live resize allocates now and then, never per frame; `histogramCount` (one pixel of every 4 × 4 inside the image
  rectangle, threadgroup atomics, 128 × 128 px per threadgroup) and `histogramScale` fill 256 bins of R, G, B and
  luma, never read back to the CPU; `inspectFS` draws the frame to the drawable, copying every pixel no overlay
  changes, with peaking (Sobel from four bilinear reads of 2 × 2 means, on the luma of the encoded values, ≥ 0.3 per
  pixel → green), clipping (before the boost: a channel at 255 → red, all at 0 → blue; with an HDR image in EDR
  against the headroom, 8 × SDR white) and the boost (× 2^stops in linear light, the image only: SDR through a
  256-entry table of the 8-bit values, then dithered again, so several stops show steps in the deepest shadows);
  `histogramFS` draws the box at the top right (under the toasts in a view under 860 pt wide); the HUD's boxes go over
  both. GPU per 3456×2234 frame (`peekaboo-bench render`, 24 MP JPEG, median of 20, three interleaved runs alike):
  present-only at fit 0.30 ms off → 0.45 (clipping), 0.47 (boost or histogram), 0.54 (peaking), 0.64 (all four); at
  1.0× 0.33 → 0.67 all four; at 8× 0.72 → 1.06. The settle frame at fit (canvas re-rendered) 3.14 → 3.48 ms with all
  four, within the 3.5 ms budget. (A linear `rgba16Float` frame for SDR too, read with nine taps, cost 3.68 ms there.)
- **Present latency**: measured present → glass on the built-in 120 Hz panel (random key timing): 13.6 ms median with
  `displaySyncEnabled = true`, 12.5 ms with 2 drawables, **5.9 ms with `displaySyncEnabled = false`**, 23.3 ms with
  `presentsWithTransaction`. Discrete updates (navigation, single zoom steps, refinements) present with display sync
  off; continuous motion (pinch, momentum, held pan keys) turns it back on so frames never tear.
- **Drawable taken ahead** (#188): each renderer takes the drawable of its next frame on a queue of its own as soon as
  a frame is presented. `nextDrawable` on the main thread within a refresh of the frame before (a zoom pressed as a
  photo lands, every frame of a pan, pinch or momentum) waited there for the compositor, 8–9 ms headless (4.5 ms per
  120 Hz pan frame); the one taken ahead is there by then. A frame asked for while it is still being taken waits for
  the rest of that wait, never for a second one: when none came (a throttled layer gives none within a second), the
  frame is skipped and drawn as soon as a retried take brings one. The drawable is held until the next frame however
  long that takes (one let go of after an idle 0.1 s left a step after a pause without a third drawable, and a zoom
  right after it waited 9 ms again); it costs an idle window one drawable's memory more (measured +60 to +150 MB for a
  5120×2880 drawable), which a trim (memory pressure, the window closed) gives back. The first two frames of a size
  and format (the first frames, every frame of a live resize, a switch of dynamic range, after a trim) take theirs on
  the main thread as before, and a take for the old size is never waited for.
  A viewer that the grid covers, or that is minimized, is drawn like one in view: on an M4 Pro's 120 Hz panel the window
  server gave its drawables back as usual, and the main thread never stood still for 19 ms or more (1,000 steps at
  30 a second and 1,200 at 120 a second, and after 25 s covered). So nothing is done for it; `--selftest --grid` tells
  (`steps.covered.stood_still`) should a later macOS change that.

## 5. App & UX

- One chrome-less window (transparent title bar, black background). Opening one file browses its folder in Finder
  order; a folder browses its images and its subfolders' (`[general] recursive`); several URLs (dropped or chosen
  together, or given on the command line) browse the images of every folder and file among them as one set. Folder
  listing happens after the first pixel.
- Several folders (`BrowseSet`): each folder's images in Finder order, the folders in the order they came, the image
  files among them at their place. Every file has one place: a folder reached again under any path (the same device
  and inode) is listed once, at its first place; a file inside one of the folders is browsed with that folder, in its
  order and under its rules (a hidden one stays out); any other file once, at its first place. The set lists item after
  item, so the item of a file follows from its path (one dictionary lookup, which also knows each folder under the
  other paths the listing met it by, a symbolic link or another letter case, and under its resolved paths, the ones
  Finder opens its files by) and an item's files are found with two binary searches (~25 lookups for 6,000 files): a
  rescan of one folder lists that folder alone and replaces its files only if they changed, and an undo puts a file
  back among its folder's files in Finder order without sorting the whole set again. First pixel first: the first image
  file before any folder (a video or a document may come before it) decodes before anything is listed; otherwise the
  first folder is listed first (when every URL before it is a folder without images) and handed to the pipeline, so its
  first image decodes while the same user-initiated thread lists the rest; at launch that first image (or folder) is in
  the launch's turn, as one file's or folder's is. Nothing per URL on the main thread: another thread builds the set's
  shape from the URLs alongside the listing (no file-system access) and hands it over with the image files before the
  first folder as placeholders, so several files dropped together browse at once, before every one is `stat`ed (a
  network volume makes that slow); the whole listing follows. The set is then a browsing set like a folder's: picks,
  the picks-only view, copying every pick and file operations with undo work across it; each folder has its own vnode
  watcher (the first 64: a descriptor each), whose rescans list that folder alone and merge it in. The photo on screen
  moved by Finder to another folder of the set stays on screen (found by its file ID with `fsgetpath`, and that folder
  lists with the same rescan), as a rename within one folder keeps it; Finder opening a file of the set that it has not
  listed yet (new in a folder past the watched ones, or before the watcher's rescan) shows it within the set and lists
  its folder again. A folder that does not list, whatever the reason, shows its toast while the others are browsed (a
  set of nothing but such folders says it in its message), is listed again when the window becomes key and joins once it
  lists; the HUD and the title name the folder of the image on screen (`Trip › IMG_0042.jpg`) when the set spans
  folders. One file or one folder never takes this path: their open is the same code as before.
- RAW+JPEG pairs and sidecars (#107, `FolderScanner.images`, `[general] pair_raw_jpeg`): every listing (a folder, a
  tree's folders, a rescan) folds a RAW into the JPEG of the same name stem and each `.xmp` sidecar into its photo, as
  `ImageFile.companions` (names), by comparing names after the bulk listing, off the main thread (the first folder at
  launch in the launch's turn, as its listing is). Finder order puts the files of one stem next to each other but for a
  few (`01.CR3`, `1.JPG`, `01.JPG`; `IMG.CR3`, `IMG.edit.jpg`, `IMG.JPG`; `Cafe` and `Café` with both files each, #219), so
  the pairs come from comparing each sorted name's stem with the one before it, without a table (one is built for the
  sidecars only when the folder has some). Only when that leaves both a RAW and a JPEG alone are those matched by stem:
  0.2 ms more for 5,000 names of which half are single, of both kinds, nothing for a folder whose files are all paired or
  of one kind. A folder without both RAWs and JPEGs and without sidecars pays one extension
  test per file (a string comparison for a JPEG, a set lookup only for other extensions). The JPEG is the entry: it decodes at the screen's size at once,
  where the RAW's embedded preview is the same JPEG behind a container or a smaller one. Navigation, the scheduler,
  the picks, the filters and the metadata sweep see one entry per pair, at no cost; a rescan compares the companions
  too, so a RAW or a sidecar that comes or goes replaces the set (with the slots kept, as for any rescan). The Trash, a
  move or a copy of a photo with companions runs in the background as one change (`FileOperations.trash(_:companions:)`
  / `transfer(_:companions:…)`: the companions follow the photo's new name, only ever to the Trash, and one undo puts
  them all back, off the main thread); the batches (every reject, copying the picks) take each photo's along. While it
  runs, the folder's rescans are held (`FileActions.isChangingFolders`), so that no listing shows the RAW alone; the
  folders they named are listed when it ends. A photo opened from Finder shows before its folder is listed, without
  companions: until then what would leave them behind is refused (`waitsForCompanions`, #217). The open's own listing
  cannot be held, and may have read a folder before the app changed it (an undo, a redo, a sidecar made, a move that ends)
  or halfway. Every file operation but an `exec:` names its folders (`ChangedFolders`), so wherever that listing lands, a
  folder, the first folder of a set, the whole set, a tree's later subfolders, one question is asked of the folders it
  brings: those the app changed since the open, or changes now, are listed once more, when nothing has photos halfway
  there, and until then their photos wait (`outdated`). So do those of a folder of a set into which Finder opened a photo
  the set had not listed. The photos of the other folders do not. When a photo came back because a redo, or the move or the
  trash of a photo with companions, failed, its folder is listed again too, but only that photo waits (`outdatedPhotos`): the
  listing of the others is good, and this one may be held for long. A photo opened by its name in another letter case is the
  one its folder lists (`ImageFile.goes(by:)`); in a folder browsed alone what is decoded of it is kept, or why it cannot
  be, and the decodes that run go on (`ImagePipeline.openedAs`). Its tags are read again by the name it is listed by
  (`readTagsAgain`), so that a mark set before counts, and once, and the undo of one finds the photo (`listed`). A move or
  a copy picks one name stem free for the photo and every companion in the destination (`FileOperations.freeName`, a few
  `lstat`s off the main thread), so a moved JPEG never pairs with another shot's RAW there. A redo goes through the same
  two functions, and the undo of a move or of the Trash (`putBack`) picks one free stem in the photo's own folder (#215);
  the undo of a copy names nothing, so each copy goes on its own. The sidecars written since the change go along: those
  beside the photo that were not there when it came (`Entry.beside`), under its very stem, since a volume that ignores
  letter case finds another shot's `img_1.xmp` for `IMG_1.xmp`. `view.raw` on a pair switches its slot (`pairRAW`): its
  full-tier job decodes the RAW (`DecodeJob.source`) under the JPEG entry's key and stamp, kept out of the cost model
  and the sweep; the entry, its tags and its moves stay the JPEG's. File items of a set (files opened on their own) are
  not paired: pairing them would mean listing each one's folder.
- Order and wrap (#118, `FileOrder`, `[general] sort` and `wrap`): every listing sorts by name first (the pairs are
  found in Finder order), then `FileOrder.arrange` orders the folder by modification date or size, a sort of indices by
  the date or size the bulk listing already returned (no file is read; ties keep Finder order), reversed for `-desc`;
  the default, by name, costs one comparison. A set of several folders and a tree order each folder in place, so
  `startOfFolder` and the folder keys are unchanged. A file put back (an undo, an unlisted file) finds its place with
  `FileOrder.precedes`, which agrees with the sort. A change of the setting lists the set again off the main thread, as a
  change of `pair_raw_jpeg` does (`rescanFolder`): the new order arrives as one `setFiles`, the photo on screen and
  every decoded tier kept (gate 3). With wrap, the pipeline's `NavModel.ring` is the set's size: offsets, ETAs, the A/B
  partner and next or previous across the end (a step, not a jump: the rhythm and the direction stay; End from the
  first photo and a click on the last stay jumps) go round, and `planPrefetch` maps its window offsets across the ends,
  each file once: the behind windows' reach (4) counts as behind, every other file as ahead, so the window ahead keeps
  its reach in a small set; the sweep goes the nearer way, half the ring each side. The first photo is prefetched on
  the last like any next one, and a memory warning keeps it as a near neighbour. The viewer goes round only
  on a fresh press of `nav.next` / `nav.prev` (a held key stops at the end), not in the burst view nor while a tree is
  still listing; the GPU preparation and the HUD lines drawn ahead take their neighbours across the ends too
  (`ImagePipeline.neighbour`).
- Capture-time order (#119, `[general] sort = "captured"`, `CaptureTimes`): the listing arranges by the capture times
  the metadata sweep (#168) read, `FolderScanner.captures`, a process-wide snapshot like `FolderScanner.order`, which the
  viewer sets only once the sweep has read the whole browsing set (`isMetadataComplete`) and clears when another set
  opens. Until then the order is name order: an order of the photos read so far would move the ones the sweep has not
  reached (it starts at the photo on screen) behind the others. The batch that completes a pass lists the set again
  through `rescanFolder`, the path a change of the setting takes: the listing and the comparison run off the main
  thread, and the main thread takes one `setFiles` (photo on screen and every decoded tier kept, gate 3), or nothing
  when the order is unchanged, which ends the cycle (the new set given to the sweep is all known, its batch lists once
  more and finds nothing new). The key of a photo is its UTC moment when every timed photo of the index gives
  `OffsetTimeOriginal`, else its clock time (one walk of the index when the snapshot is made), plus its camera's offset
  (`view.sync_clock`, by `CaptureMetadata.camera`, held by the viewer for the session in both bases, clock and UTC,
  since a photo read later can switch the index from one to the other); photos without a time follow, in
  Finder order. `FileOrder.precedes` agrees with it, so a file put back finds its place. Bursts are made from the
  browsing set as it is, so they follow the new order with the batch after it. A tree or several folders order each
  folder in place, as for the other orders, unless they are merged.
- Folders merged by capture time (#205, `[general] merge_folders`, off by default; `BrowseSet.isMerged`, MergedSet.swift):
  the images of a tree or of several folders in one order across its items. The listing is the same (folder after folder,
  names first); the batch that completes the sweep's pass asks for a rescan that lists nothing (`setReorders`), which
  sorts the set off the main thread (`BrowseSet.timeline`: one lookup of each photo's folder and time, Finder order
  within a folder, one sort) and lands as one `setFiles`, or as nothing when the order is unchanged. A rescan under way as
  the last capture times arrive has the folders sorted by them but not merged: it is dropped and made again. Everything a
  rescan does for a set laid out item after item stays as it is: `Rescan(set:)` and `FolderTree.regrown` take a merged
  set's images apart by item first (`BrowseSet.apart`), replace the listed folders' images and merge again, so a change of one
  folder lists that folder alone. The main thread's questions branch on `isMerged`: a photo is found by its name, then its
  folder; an undo's place is a binary search by time, folder and name (`BrowseSet.precedes`, which agrees with the sort);
  `nav.next_folder` / `nav.prev_folder` walk to the nearest photo of another folder, comparing the folder part of the URLs
  as stored. The rescan hands over the set with its images, so `isMerged` always says how they lie. A set already merged
  stays so while the sweep reads a photo that joined it. Resume remembers any photo of a merged set, its first one too,
  which is not where the tree opens. The photos are named after their folders while they come from more than one
  (`spansFolders`); a rescan says so with its set even when the files are as the viewer has them (a folder's only photo
  moved out, or back by an undo), and the HUD, the lines drawn ahead (`HUDState.folders`) and the list's rows follow. A
  rename (#125) in a merged set lands as one `setFiles` too: the listing at its end takes the set's own files under their
  new names, sorts by the capture times that followed them and hands both over; a merge asked for but not taken as the
  rename began is part of it.
- A folder with its subfolders (#120, `FolderTree`, `[general] recursive`, on by default): its own images, then each
  subfolder's, depth first, Finder order at every level. It is a `BrowseSet` whose items are its folders (`tree`: each
  item's path under the root and its depth), so picks, the picks-only view, copying the picks, file operations with
  undo, the image list and the HUD's names (the path under the root, `Ceremony/Card 2 › IMG_0042.jpg`) work as for
  several folders; `nav.next_folder` / `nav.prev_folder` (`opt+down` / `opt+up`) find the next or previous item that has
  images with a few binary searches. The bulk listing returns a folder's subfolders with its files at no extra call (one
  `fstat` for its identity, so a folder reached twice by a hard link or a firmlink is listed once); symbolic links to
  folders are never followed, hidden folders and packages (one UTType lookup per extension, cached) are left out, and so
  are the folders the file operations move and copy to (`FolderTree.Skips`: the endings of the slots' and bindings'
  relative destinations, a batch's too (`Action.target`), `./_keep` and `../Selects` next to any photo, absolute ones by
  their path under the root, the folders a move or copy made this session, the folder panel's New Folder included, and a
  folder of the tree that held none of its photos when a move or copy put photos there, found with a lookup and two
  binary searches), so a move to `./_keep` leaves the set as in one folder and copying the picks into an empty `Selects`
  of the tree never doubles them; a listed folder the tree leaves out now goes with its next rescan
  (`FolderTree.regrown`). A folder without
  subfolders the tree lists is one folder, the same code as before: its root is listed by the tree lister in the same
  `getattrlistbulk` pass (7.81–7.88 ms for 5,000 files against 7.82–7.88 ms for `FolderScanner.browse`, medians of 30
  alternating calls, release build), and a folder without subfolders never lists more; its rescans list it with its
  subfolders' names (`FolderTree.relisted`, the same pass), and once an import makes one it is a tree. One whose
  subfolders hold no images yet is a tree whose images keep their plain names (a tree's set names folders once its
  first and last images are in different ones), watched with them, so the photos copied into an empty card folder show.
  First pixel first: the root is listed as one folder is (at launch in the open's turn) and its first image decodes as
  soon as it is listed; a root without images lists depth first until the first folder that has any (at launch at most
  32 folders or 5 ms in the open's turn: the listing thread goes on from there and presents them). A tree left on a
  photo of a subfolder finds that photo by its path (one `stat`: the size and date remembered), or renamed in its own
  folder (one listing of that folder), and decodes it before the folders up to it are listed (a resume position is the
  photo's path under the root; the root's own photos keep their names); a photo not there as it was lists nothing past
  the root before the first frame. The rest is listed on the same thread: a batch is handed over once 5,000 images wait
  or 50 ms after the last one, each with the set of every folder so far, built there; the main thread swaps the set in
  (O(1), the old one freed off it) and appends the images (`ImagePipeline.appendFiles`: O(batch), one hash per name into
  a dictionary sized once per batch, the photo on screen and its decodes kept; a name that repeats, as camera cards
  repeat `IMG_0001.JPG`, takes its name's entry and leads to the file of that name before it, `earlierOfName`, so no URL
  is ever hashed). The first images of a tree still listing head forwards, also from their last one. The HUD counts the
  images so far (`12/3400…`), the image list counts its rows anew below the others, `nav.next_folder` says that more
  folders come, and the picks' read, the filters (the picks-only view's included) and the watcher wait for the whole
  set. Another open stops the listing between two folders, the search for the first images and the folders up to a
  resumed photo included, and drops the watchers of the set before (their items are another set's). A tree stops at
  100,000 images (the first folder that has any always lists) or 10,000 folders, and says so in a toast. Its set keeps the
  paths of the folders left out (`BrowseSet.Tree.beyond`): a rescan that finds other subfolders, or room for the first of
  those (photos went), adds them and the new ones in order, up to the first that does not fit. What is in the tree stays, also
  after a new folder that does not fit. A refused folder opens again, with its subfolders, once it may be read.
  One FSEvents stream watches the tree (a vnode watcher per folder would hold a descriptor each), from the event taken
  before its subfolders are listed (at launch right after the first frame: it asks fseventsd, ~10 µs, 0.1–0.2 ms the
  first time in a process), so nothing that changed meanwhile is missed. It reports files, and drops on its queue an
  item whose metadata alone changed (a Finder tag: every pick, reject and rating) and a hidden one; the folders the
  rest are in are found among the items (a folder the set does not hold, by its nearest ancestor that it does) and
  listed with their subfolders off the main thread, compared there as #148 does; a folder whose subfolders changed
  regrows the tree there (`FolderTree.regrown`: a new folder is listed whole, one gone takes its images along), and the
  main thread takes the new set in O(1). FSEvents gathers an item's flags for some 30 s after it changed, so a tag
  written on a photo made in that time still lists its folder. The app's own move to `./_keep` comes back as events of
  the photo's folder and of `_keep`, one rescan of that folder, which finds the set already reflects it.
  Release build, headless, M4 Pro, 24 MP JPEGs (APFS clones), medians of 15 warm opens in 3 processes: a tree of 5,000
  images in 20 folders shows its first image 31.3 ms after the open (the flat folder of 5,000: 47.4 ms, its listing
  takes longer), is listed in 28.3 ms, in one batch of 1.0 ms of main thread; 50,000 images in 525 folders: first image
  29.8 ms, listed in 141.6 ms, 10 batches of at most 1.48 ms (p90 1.67) of main thread (an append of 5,000 images alone:
  0.58–0.97 ms, 1.3 and 2.1 ms where the name dictionary doubles, at 25,000 and 49,000 images; `setFiles` of 50,000:
  4.7 ms). A step (→ and its Core Animation commit) while those 50,000 are listed: 0.27 ms, at most 0.52 ms over 88
  steps. Left on a photo of the 15th of 20 folders, the tree of 5,000 opens on it after 33.0 ms; on the 39,000th photo,
  the tree of 50,000 after 28.7 ms (162 ms when the folders up to it were listed first). Left on the 25,003rd of 30,002
  photos in 301 folders and edited since, the tree shows its first photo after 27–29 ms, at launch too (108–113 ms
  when the 250 folders before it were listed first, in the launch's turn at launch). At launch, a folder whose first
  500 or 2,000 subfolders hold no photos takes 3.9–4.5 or 7.1–7.2 ms of the launch's turn (33.6–35.4 and 59.0–59.4 ms
  when the whole search ran there; its first frame comes as soon either way). Ten cards of 5,000 whose names repeat in
  each: batches of at most 1.65–1.70 ms (11.0–11.5 ms when repeats were hashed by URL); `setFiles` of such a set of
  50,001 after a move 4.5 ms (12.1), of 100,001 9.0 ms (29.4), unique names unchanged (5.1 and 11.7 ms).
- Keys: one `NSEvent` local monitor; chords match the **physical key** through the ASCII-capable layout, so
  bindings work under the Korean input method. Keymap contexts `normal` / `zoomed`, chord sequences ("g g").
  The keymap fires on key-down; the monitor's key-up ends what is held: a pan key, and `zoom.hold` (`` ` ``, or a
  ⌘-click until the button comes up), which shows 100 % around the pointer through the renderer's own zoom path and
  then restores the zoom mode and pan centre it saved (`Renderer.viewState`). A still ⌘-click presents as the key does:
  only a drag begins the drag's display-synced interaction, and its release ends that and the hold in one geometry pass.
  Navigation pays one optional check (a hold the action turned on ends with its photo).
- Swipes, clicks and mouse buttons (#129) are chords of the same keymap (`KeyChord.pointerEvents`: `swipe_left`,
  `click`, `mouse4`, …), resolved and run by the code a key press runs (`ViewerWindowController.press`), so there is no
  second event system and a step costs the same. None is bound by default: the set of those the keymap uses is read from
  it at the first pointer event, and an event that is not in it (an empty set) goes on as before. A two-finger swipe is
  told from the scroll events (`ViewerView.scrollWheel`): a gesture that begins while the photo fits and a swipe is
  bound sums the fingers' movement, runs one binding once that passes 30 pt clearly along one axis, and ignores the rest
  of the gesture and its momentum. Until then each event asks again whether it may be one: a photo zoomed in meanwhile
  pans, and ⌘ zooms. A bound click runs on the button's way up, since a press may still become a drag; it waits for no
  second click. Until the press has moved 3 pt it draws nothing and begins no display-synced interaction, so a click
  costs what a key does, but the pan counts from the button going down (`dragBy`'s `.mayBegin` and `.stationary`): the
  photo then goes as far and is flung as fast as without the binding. The press that brings the window forward is no
  click, and is told apart by time: AppKit makes the window key before it delivers that press (and asks
  `acceptsFirstMouse` of a key window too), so the press is older than the window's key status.
- Navigation never shows a blank frame or spinner: the HUD's info line switches to the target in the same frame (drawn
  ahead for the neighbours, below); the previous image stays until the target's first tier is ready; swaps are instant
  and geometry-identical. The window's title follows at a pause.
- Config: TOML at `~/.config/peekaboo/config.toml` (`$XDG_CONFIG_HOME`, `$PEEKABOO_CONFIG`), hot reload, errors
  as a toast; actions `namespace.verb[:arg]` (see `Sources/PeekabooCore/Model/Action.swift`), move/copy and
  open-with slots. The Settings window (⌘,, built on first use) writes the same file through minimal text edits
  (`TOMLEditor`: comments and layout kept, each edit verified by parsing it back); the file stays the single source
  of truth and its reload is what applies a change. The file Peekaboo writes is generated from the code's defaults
  (`ConfigFile`, `Keymap.defaultGroups`): every setting active, the whole keymap (`[keymap] defaults = false`), and a
  generation number; a second after launch, off the main thread, an untouched starter file of an earlier version is
  rewritten and an older generation gets the later settings and default keys appended. Loading it at launch (read,
  parse, apply, on the main thread; `peekaboo-bench config`) takes 0.28 ms in a fresh process and 0.11 ms warm, against
  0.08 / 0.02 ms for the commented starter file it replaces; the built-in keymap, built from the same table, takes
  0.23 ms instead of 0.33, so the config work before the first frame went from 0.41 to 0.51 ms. Decoder and trace
  switches are process-wide flags set once per config apply, never looked up per decode.
- Share, drag out, context menu (#122): `NSSharingServicePicker` and the context menu (`ViewerView.menu(for:)`) are made
  when asked for (`file.share` / `file.share_picks`, a right-click), so launch and navigation pay nothing for them; the
  menu's marks are read from the picks the viewer already holds. An ⌥-drag begins an `NSDraggingSession` with the file
  URL (copy only) and the file type's icon as its image (nothing read or rendered): ⌥ is free on the mouse, while a plain
  drag pans a zoomed photo and moves the window at fit, and ⌘ holds 100 %. The window ignores a drop from its own view.
- Metadata window (#121, `view.metadata`, ⌘I): built the first time it opens, never at launch; closed, a step pays one
  branch for it. Open, it follows the photo on screen only at a pause (0.5 s after the last step, the resume pause's
  `quietTime`: never in a skim or between the steps of a 3 Hz cull), as the title does: the file's properties and XMP,
  and its XMP sidecars (a camera RAW's, or the pair's RAW's: `MetadataReport.sidecars`, one extension test for any other
  file), are read on a utility queue (`MetadataReport.read`: 0.06–2 ms warm for most files, 4–8.5 ms for 250 XMP fields,
  no embedded preview read) and only the latest photo's report lands; a file written in place (a new `version`) is read
  again. The list is one view that draws the rows in view
  (`MetadataListView`): an update sets ~100 rows in 0.04–1 ms of the main thread and the next commit draws ~30 of them in
  ~0.9 ms, where an `NSOutlineView` cost 7–11 ms per photo to expand its sections and an `NSTableView` of labels 6–8 ms of
  layout. MapKit is never linked (a test reads the binary's load commands): the first map to show (a photo with GPS,
  its section expanded) loads it with `dlopen` on the utility queue, then makes the `MKMapView` on the main thread once
  (~40 ms), driven through the Objective-C runtime. Collapsed sections are kept in the defaults
  (`PeekabooMetadataCollapsedSections`), read when the window is built.
- File actions: trash with ⌘Z undo, move/copy to slots with undo, reveal, copy path/name/image, open with;
  stars/labels/flags as Finder tags. An action on many files is one entry of the undo stack (`FileOperations.Batch`):
  the file work (`trashAll`, `moveAll`, `copyAll`) runs on a utility queue and notes each file's identity (`Stamp`, one
  `lstat`) right after its change, so that recording it is O(1) on the main thread; its undo and redo are taken off the
  stack and run there too (`takeSlowUndo`, `perform`, `finish`), each file with the checks of its own change: one that
  can never come back is dropped and named, one that may (a read-only folder) stays on the stack as a smaller batch. A copy on a
  volume without a Trash can never be put away: its undo leaves it and drops the change, which would otherwise stay on
  top and fail every ⌘Z after it. An undo or a redo that gives a file back as a new one (copied from another volume, or
  copied once more) hands its new identity to the other changes on both stacks that are about that very file
  (`NewFiles`, by volume and file ID): the rename before the move can be undone too (#125). Not that of a sidecar that was
  written since: it goes along with its photo, but to the copy before the move it is no longer the file that copy made,
  however often the move is undone and redone. Nor that of a copy made once more while the first one is still there, moved
  on by a later change. And not always on a nearly full card, which can give the ID of a photo that was moved away to the
  next one that comes back: of two photos of exactly one size that had one ID in turn, the undo of one's rename is refused
  as if the photo had been replaced.
- The Trash of a card (#259): on some mounts of exFAT and FAT32 (of exFAT disk images one in three in one hour, one in
  twenty in another) `FileManager.trashItem` fails for every file for as long as the card stays in (`NSCocoaErrorDomain` 512
  over `NSOSStatusErrorDomain` -36), though it has just made `.Trashes/<uid>` there and a rename into it works.
  `FileOperations.renameIntoTrash` does that then: after that very error only, so that a Trash that works costs nothing
  more, under a free name, and only while neither folder is a symbolic link, as a card may come from anywhere. Whatever
  else fails keeps macOS's error; a locked file gets the same one there, and its rename fails. What `trashItem` would add
  is the note for Finder's Put Back, in the `.DS_Store` there.
- exFAT has no exclusive rename (`renamex_np` fails with `ENOTSUP`): a name is looked up, then taken, and two photos of one
  name from two folders, trashed or moved at the same moment, replaced each other. So one thread at a time does both
  (`FileOperations.takingAName`), by volume: a network share that hangs keeps no card waiting. A file that another app makes
  between the two could still be replaced.
- The order of the undos (#229): what runs off the main thread (a copy, a move to another volume, a photo with its
  companions, a batch, a slow undo or redo) takes its place on the undo stack as it begins (`FileOperations.begin`): an
  entry that only holds it, until `record(_:at:)` puts the change there, below those recorded since, or `drop` takes it
  away. An undo that comes to such a place waits (`undoAwaits`, one flag for the usual press): it joins the line of those
  that wait for a rename (`waitingUndos`, below), for `commandPatience` at most. An undo or a redo that fails drops the whole
  line. When nothing comes of another change, the undo in line for it goes, or the redo of what was undone before it, with all
  behind that, which would change older things; those before it stay (`since`: what came after the change, that is how many
  undos and redos are not for it). What was passed over drops none, as no undo in line is for it, and none becomes one for it:
  when it ends while undos wait, it keeps its place as if it still ran (`undosWait`), and is on the stacks once the line is
  empty. A quit that waits for a photo drops the line, as the app would end in the middle of the next one.
- What does not get on is passed over (`passOver`): the photo that an undo has waited for, or a batch, an undo or a redo that
  has done no file for as long (these refuse an undo rather than keep it waiting). An undo then goes on to the newest change
  before it that is not about its files, and off the main thread whatever it is, as its disk may be the one that does not
  answer. The changes about its files stay where they are, by every name and folder these have had: the walk down the stack
  collects them (`Walk`, a set: a batch has thousands). A redo that is about its files is refused until it ends
  (`redoAwaits`), as it would take a photo apart that is still on its way; one about others goes ahead. Nor does what is
  passed over hold the folder's rescans any more (`isChangingFolders`): what it has halfway is still held by name
  (`stillCopies`, `stillParts`), and the folders are listed again when it ends. From then on only its photos wait for that
  listing (`listedHalfway`), as one of them may have been listed without its RAW.
- The redo stack is in the order the changes were undone, on the clock of the undo stack: an undo that was passed over and
  ends late is still redone in its order. A change that is made drops what was undone before it began. While it is only being
  made that is out of reach, and can be redone again when nothing comes of it.
- What runs is listed once (`FileActions.InFlight`): its place, what it is doing in the words of the toasts, the files it
  holds and the folders it changes. Why an undo, a batch or a rename cannot start now, and whether the rescans wait, is
  read from that list (`busy`, `busyBatch`, `isChangingFolders`). A print (#133) is not in it, as it changes nothing: a batch
  and a rename wait for it, and an undo or a redo that renames photos or turns one (`printing`). While a photo is being copied, or is on
  its way with its RAW, what would take one of its files away or rename it is refused (`stillCopies`, #244), before a question
  is asked and again after the answer; a batch, and an undo or a redo of one, holds the photos it has yet to do. Where a photo
  is being taken away or put back, or comes with its RAW, it is not copied nor marked either (`stillParts`): it may be listed
  there without its RAW; the undo of its mark comes before that of the change that takes it away, and would find no photo; and
  a move to another volume fails when its file changes meanwhile. Where it is only copied from it is whole; and a photo that is
  renamed keeps its marks and their undo. The copy of the picks, which reads the flags again on its own thread, asks there
  again (`mayCopy`), as another app may have flagged one since. A photo is known by the URLs of its files where they are and
  where they come to, with a number when that name was taken, and by its file ID (`PhotosOnTheWay`: dictionaries that the
  operation's own thread makes, no disk is asked). One of the same name whose folder is open by another path than the
  operation's (a link, another letter case) is asked about once more by the operation's own (`respelled`,
  `ChangedFolders.others`): only that asks a disk on the main thread, the one of the photo's own folder, and not where the
  operation has the folder by this path too. A copy leaves out a RAW that the folder holds already (`copyWhole`), so none
  starts in a folder where an undo, a redo, a rename or what takes photos away still changes files (`stillChanges`): the undo
  of the first copy would delete the RAW that the second one counted on, and leave the JPEG alone. Folders are told apart by
  their resolved paths, or by their names while the operation's own thread still looks these up (`ChangedFolders.lookUp`): it
  may stand still there (a share that hangs), and the main thread never waits for it. Nor does it ask again for a folder that
  photos are on their way to: another one goes there in the background, and its own thread finds out whether something changes
  that folder by another name.
- A copy opens all of a photo's files before it copies the first (`FileOperations.copyWhole`, #218) and copies from the
  descriptors: to a card the RAW waits seconds for its turn, and another app that trashes, moves or renames the photo
  meanwhile would take it away from a copy by path. A companion that is gone before that is named in the toast
  (`Grouped.left`). On one APFS volume it is `fclonefileat`, the instant clone it was; across
  volumes `fcopyfile` keeps what `copyfile(COPYFILE_CLONE)` keeps (a test compares the two on APFS, HFS+ and exFAT), and
  a file whose size or date changed meanwhile is thrown away rather than left as half of two versions. exFAT, FAT and
  some shares have no extended attributes: macOS keeps the tags of `IMG_1.CR3` in a file `._IMG_1.CR3`, which goes with
  the name and not with the descriptor. Those are copied to an unlinked temporary file as the photo is opened
  (`Opened.attributesApart`; asked of the volume, and made only for a file that has any).
- Names as stored (#216): a file URL holds every name decomposed (`e` and its accent), and what is made or renamed by
  `url.path` is stored so. A URL stays the identity of a file everywhere (sets, dictionaries, the watchers), as Swift
  and the file systems find it by either form; what makes, moves or removes an item goes by `FileOperations.Item`, its
  folder's path and its name as the folder stores it (`storedName`, one `getattrlist` in place of the `lstat` that asked
  whether it is there), and an entry of the undo stack keeps the name that its undo gives back. APFS does not even find
  a name of more than 255 UTF-16 units decomposed by a URL's path (it takes them composed from other apps, and no URL
  opens them; Peekaboo makes none). On exFAT and FAT every name is stored composed, and macOS lists it decomposed and
  calls the item by the form it was made or first looked up by since the card was put in: by the other one FAT renames
  nothing and exFAT deletes nothing. From a card that was just put in, a name so reaches the Mac decomposed. There
  Peekaboo makes files, and looks for them, by the form of a URL, which is what other apps go by (#236):
  `StemIndex.spelled` decides it for a move, a copy, a rename, their undo and redo, and a sidecar, with one `statfs` per
  folder and operation, and none for an ASCII name. A name of more than 765 bytes in that form is refused, as macOS lists
  it cut short on exFAT and not at all on FAT. The names that an undo and a redo give on the Mac stay as they were: the
  entry of a redo keeps the first letters of a photo that is on a card meanwhile (`StemIndex.letters`). macOS removes the
  `._` file of a photo along with it only while that name fits 255 bytes, which it often does not in the form of a URL (from
  28 Hangul syllables of three letters on); `removeFile` removes it then. `Process` decomposes the environment and the arguments, so an
  `exec:` command's go there spelled in ASCII for the shell's `printf`.
- Folders as typed (#228): `createDirectory` decomposes a name as well. The letters of a slot or a path stay in the URL
  that `FileOperations.destination` makes of it (percent-encoded from the path itself: such a URL is not `==` to the usual
  one, so what tells folders apart compares paths; an ASCII target gets the usual one), and only `makeFolder` reads them
  there, when the folder is missing: `mkdir(2)` for it and its missing parents, on APFS alone. The other volumes have one
  form for all names, and a folder that was made composed on an exFAT card no app can delete by the name that macOS lists,
  until the card is put in again. `..` next to a photo is taken as text, as a merge of URLs does: `standardizingPath`
  follows a symbolic link there when something is at the other end, and the photo would go beside the folder linked to.
  A folder is looked up by its usual URL first (a FAT card can rename it only by the form of that lookup), and the change
  that is recorded has that one. The letters of the folders that a change left and went to are noted with its disks
  (`Disks`, below), off the main thread: a lookup for each name of a folder's path that is not ASCII, once a change. An undo
  or a redo asks for them when it makes a folder anew.
- The disks of a change (`FileOperations.Disks`): an entry with a file below `/Volumes` notes where the disk of each of
  its folders is really mounted (`ATTR_VOL_MOUNTPOINT`: `/Volumes/nas/photos` as well, while a plain folder or a link
  there is no disk) and the UUID of each disk, read once on a utility queue when it is recorded (one `getattrlist` a
  folder and one a disk, not a file); so are the letters of a folder whose path is not ASCII (#228). Its undo and redo look
  once whether that disk is there (two `getattrlist`, under 10 µs), on the main thread for a change that is made there: a
  key pressed right after ⌘Z must find the photo as the undo left it. They look again when a file fails, or
  a copy to put away is not found: with the card pulled halfway, the rest waits for it. So does a RAW that an undo could
  not put back beside its JPEG for that (`Work.rest`): a change of its own on the undo stack, under the stem the JPEG
  got. Once its own undo has brought it there, it is of the JPEG's
  change again (`Entry.photo`): one redo takes both, under one free stem (#215). A redo has no such rest: it is made
  as the first time, and its undo puts the photo back beside what stayed. A device number and a file ID are not
  enough: a card put in again gets another number, so a `Stamp` compares without it, and two cards mounted in turn
  share theirs, with the same IDs for the same photos. Only a disk keeps a change so. A folder that is gone from a
  disk that is there does not, or the ⌘Z after a deleted folder of copies would never reach the change before: an undo
  makes the folder anew to put files into (`restore`, never where a disk was), and what was in it is gone for good.
- Picks (no database: the Finder tag `Pick` on the file): the folder's tags are read once per listing on a utility
  queue after the first frame (one `getxattr` per file, four lanes: ~40 ms for 5,000 files; a rescan reads only the
  files that are new, changed in size, date or inode, or back after the viewer moved them out) and kept current from
  the flags the app writes. An undo that brings one photo back reads the folder in the same way (`restore`), and the
  metadata sweep goes over it again after that: what the viewer knew of the photo went when it left, the rating in its
  file too. With 5,000 photos, 3,750 of them marked, that is 1.5 M instructions of the main thread in turns after the
  undo's own, which takes 24.5 M.
  The picks-only view is a browsing set of its own handed to the pipeline (`setFiles`), so
  navigation, prefetch and the HUD work on it unchanged; the full set waits beside it. Entering it finds the picks
  through the pipeline's lookup by name (O(picks), not a hash of every file), and the new neighbours are prefetched
  as after a step, however long the photo was looked at (§3); the photos it leaves out keep their tiers set aside in the pipeline
  (§3), so when it ends on the photo it began on, the ones decoded around that photo are there again (their GPU resources
  are prepared in the turn after the toggle's frame, which keeps that turn as short as before). It is the filter `Picks`
  (#98): the filter, an AND of a flag, a rating and colours (`BrowseFilter`), is evaluated from the same read, which keeps
  each marked file's colours with its flags and rating (16 bytes a file), and works the same way.
  A file's colours are those of its tags and of its Finder label number, the colour bits of its Finder info, which is
  all a label set through `NSURLLabelNumberKey` (another app's, or an older system's) carries; the HUD shows it, and
  both reads count it.
  The marks are kept by file name, checked against the URL (a set of several folders keeps a shared name's other files
  by URL), as the pipeline's lookup is: a walk of 5,000 files hashes their names (0.12 ms, against 0.6 ms for their
  URLs), and a lookup through the pipeline takes no name from a URL. Entering a filter looks up the marked files it
  keeps, or for a filter that keeps unmarked photos the marked ones it leaves out and copies the rest in order, and
  walks the folder when more than half of it is marked; it also says where the photo on screen lands, so nothing
  searches for it. A navigation pays one lookup (~40 ns) for the photo it leaves, and when that photo no longer matches
  it leaves the pipeline's set in place (`ImagePipeline.removeFile`): the files and slots after it move down one place,
  the lookup notes the position that left, and nothing is hashed or checked again, where a new set of thousands of files
  cost the key press ~1 ms. Replaced lists are freed on a
  utility queue (their last release is 0.65 ms per 5,000 files on the main thread). Copying every pick reads the tags
  again, then copies on a utility queue through the same never-overwrite placement as `file.copy`, and its copies are
  one change of the undo stack. Every reject at
  once (#109, `file.trash_rejects` after a confirmation, or `file.move_rejects`) takes the rejects the viewer knows out
  of the browsing set in one pass and one `setFiles` (the files found by name, then URL; their marks cleared; the list
  of them kept for the next read, which hashes their URLs off the main thread): for 4,000 of 5,000 photos the turn of
  the key takes 2.7–3.5 ms (the set's change 1.7–2.0 ms of it, the toast about 1), where one at a time cost each press
  a `setFiles` (4.6 s of main-thread CPU for 4,000, and 10.1 s for their undos, each sorting the set again). The files
  go on a utility queue, each only while it is still flagged Reject; the rescans wait for the end, whose one listing
  brings back what stayed (an unflagged or locked photo), and an undo's brings back every photo it put back, in one new
  set (its key's turn 0.4–0.6 ms). A set of files opened together (#91) has no folder listing for them: the batch hands
  over the files it left in place or put back, and the listing looks at each (one `stat`, on its queue). A redo names
  its files on its own queue and takes them out in one turn too (2.3 ms). When the photo on screen stays, `setFiles` plans
  its new neighbours as after a step there, however long the photo was looked at (`neighboursSince`, §3), after the batch as
  after the listing that ends it (24 MP: → sharp in its own turn, 0.3–1.1 ms after a batch or its undo).
  Any other listing that brings photos next to the one on screen (an import, folders merged by capture time) may be one of
  many (`setFiles(oneOfMany:)`): a user who rests has them decoded once none has come for 0.5 s (`quietMs`), so that not
  each is decoded as it comes (ten of 7 MB, 0.4 s apart: none while they come, then the three next to the photo). The look
  at the photo on screen goes on in both cases, and with it the wait for its full tier (60 MP, another neighbour every
  250 ms for 3 s: decoded after 0.5 s). Photos that come more than 0.5 s apart are still decoded one by one.
  The batch runner (#124, `batch.picks:` / `batch.filtered:`) is the same machinery for any photos: a trash or a move
  goes through the rejects' batch (`FileActions.removeAll`, none skipped), a copy through the picks' copy, an open with
  is one request with every file, and an `exec:` runs its command once per photo at utility QoS
  (`Process.qualityOfService`: a child does not inherit the queue's, and at default QoS a `sips` competes with the
  decodes), each waited for (`FileOperations.execAll`). Each is a job that holds the folder's rescans
  (`InFlight.holdsListings`) and ends with one listing (`.batchEnded`): 5 outputs written into the folder browsed, 50 ms
  apart, list it once where they listed it 6 times without the hold. Esc sets the job's flag, which the loops read before
  each file, and terminates the command that runs (`killpg`: a `Process` leads its own group); the key's turn pays one check
  of it, and nothing else of the batch is on the navigation path.
  Marks for many photos (#115, `batch.*:meta.*`) are such a job too (`FileActions.markAll`), but change no set and hold no
  rescans: `FileOperations.tagAll` reads, changes and writes the tags of one photo after another, one entry of the undo
  stack at the place its key had. A photo whose tags do not read (they would be written over) or whose label is refused
  after its names were written keeps, or gets back, those it had. A photo not done yet is held as a copy's is, so no other
  mark falls between its read and its write, or between them and the undo. Nothing is told photo by photo: `.marked` ends
  the job with the names, which the next folder-wide read takes for unknown (`picksToRead`: writing a tag changes no size,
  date or inode), and its landing is the one change of the marks, the counter and the filtered set; a tag read of one photo that
  lands before it leaves the marks to it, and a batch of the picks waits for it (`marksDue`), as a filter begun meanwhile
  does. A read of the folder that begins while marks are set, undone or redone leaves them out, and an undo or a redo drops
  the one in flight: either would find some photos before and some after. With `[rating] xmp` each sidecar is written
  in a turn of the sidecar queue (`guarding`), in line with those of single marks, and only then the rescans wait for the end
  and the folder is listed once, as the photos' sidecars may be new.
  Printing (#133, `file.print`, `batch.*:file.print`) is a job that changes nothing: undo and redo do not wait for it,
  but for those that rename photos or turn one (`changesPhotosNext`), as it reads them by their names, turned as they
  were. macOS's print panel is a sheet on the window in front (`NSPrintOperation.runModal`), and with it closed AppKit asks
  for the pages on a thread of its own (`canSpawnSeparateThread`; `PrintPages`, one view of the paper's size that draws page
  after page). `SheetLayout` says which photos a page has and where, a grid of equal cells, and draws a photo and its caption
  in one; it is all that the panel's section changes and that is remembered (`ViewerUIState`, once a print was made). Each
  photo is
  decoded as idle work, deferred (`runWhenIdle`), at the size it has on paper, once the viewer has nothing to decode; the
  scaling and the JPEG that goes into the PDF as it is are made on AppKit's thread. One photo is held at a time, in a
  buffer pool that keeps none; Core Graphics keeps a copy of every JPEG of a PDF until the last page is drawn.
  Names and marks are those of the moment of the key, one value with the photo's file (`SheetPhoto`), so no page number or
  chosen range can part a photo from its name. `SheetName` looks at all names of a print at once: the number of each is the run
  of digits that has many values among them, at its place from the front or from the back, so not the year they share, and among
  those that have one number in common the run that has most values there too (a day, a roll); photos of one name get the last
  folder names that differ. A cut (`CaptionName`) takes letters out between what must stay (those numbers, the folder's first
  letters that differ), and never a part of a number. All captions are set in one font and drawn at their
  size: a line in a font just made costs Core Text six times as much, and `⚑`, which the system font lacks, has its own font
  named (12 by 12 cells with names and marks: 17 ms before, 5–6 ms so; Hangul names 7–10 ms, Japanese ones 13 ms, as Core Text
  looks for their fonts). A stop (Esc, a quit) is seen within 0.1 s or after the decode under way: the page sets the
  job's disposition to `.cancel`, and AppKit drops the job and the PDF begun. The panel's preview draws on the main thread
  and never waits: grey boxes, until the pictures of the pages it asked for are made, photo by photo, the page it asked for
  first before the others, and none any more for a grid that was changed or a panel that was closed (300 photos, the grid
  changed twice in 1.5 s: page 1 is there after 2–3 s, 20–59 s when the pages asked for before were made first). The end of
  a PDF and the start of the table it points to are checked, as AppKit calls one that a full disk cut short a success
  (`isWhole`). An undo or redo of
  a batch may run beside a print: the toasts show the progress of the one that began last (`toasting`). Debug build: 40
  different photos of 11–60 MP, one a page, take 4 s, for a PDF of 21 MB (Core Graphics stores an identical picture once), with
  no turn of the main thread above 1.1 ms. Release build: 5,000 photos of 1,200 px at 5 by 7 take 14 s, for 143 pages of
  120 MB, and at most 157 MB beside the viewer's; whole camera files take 88 ms (JPEG, 11–60 MP) or 25 ms (HEIC) each; ⌘P
  with 5,000 picks takes the main thread 4–6 ms before the panel opens (12 ms and more when two folders have every name in
  common), and a page of the preview 2 ms at 4 by 5 and 9 ms at 12 by 12 with marks.
  Exporting (#127, `file.export:<recipe>`) makes one new file on a serial utility queue of its own (`FileActions.exports`), so
  that a second export waits for the first and the other cores stay the viewer's. The key's turn of the main thread reads the
  recipe (`ExportRecipe`) and takes the turn on screen; the rest is `PhotoExporter`'s, with a decoder and buffers that the
  viewer does not share. It decodes at twice the size asked for, or more, where the photo has that: ImageIO's reduced JPEG
  decode at the size itself, scaled down by a last small step, gives fine lines false patterns (`testFineRingsGetNoFalsePattern`:
  a contrast of 96 levels where the export now stays under 70). Then vImage scales the pixels (Lanczos) and Core Graphics
  draws them turned, on white, in 8 bits of sRGB or of the photo's own space. That is drawn 16 rows at a time, and the file's
  bytes get their room at once: Core Graphics keeps its converted copies of the last 32 images that it drew, whole ones of 94 MB
  each at 24 MP, and the allocator the blocks that growing data leaves behind (660 MB after 70 exports of 24 MP; now none).
  What the file says of itself is a list of what goes in, not of what stays out: the EXIF, TIFF and IPTC fields named in
  `PhotoExporter`, so a place that a camera writes where nobody looked for it is not in the export. HDR photos are decoded in SDR
  whatever `[decode] hdr` says. A RAW that gives nothing but zeros is decoded once more (Apple's decoder has made a black
  picture of a healthy CR3, and the right one a moment later), and is not exported when it gives them again.
  The bytes go to a hidden file in the folder, which gets its name by an exclusive rename once they are all there
  (`FileOperations.export`). A name counts as taken too when a RAW or an `.xmp` there has its stem, since the listing would
  pair the two, hide the RAW and trash them together. One recipe always gives one photo the same bytes, so the same export
  again is found by comparing them. Undo trashes the file, by the rules of a copy's undo. While it is made the photo is held as
  a copy's is (`InFlight`), and one that is being written to or is on its way with its RAW is refused (`stillParts`), as is one in
  a folder where a rename runs; the folder's listings go on. Another app may rename the photo while its export waits: the
  file read must have the file ID that the photo had at the key press, and be the same after as before: one that is written to
  meanwhile may give half of a picture. A quit waits until none was done for 30 s (`FileWork.watch`).
  A batch of them (`batch.picks:file.export:…`, `FileOperations.exportAll`) is one block of that queue and one place on the undo
  stack. It takes minutes where every other batch takes seconds, so it holds nothing: no photo (`InFlight.holds`: refusing the
  trash of 500 photos for two minutes would cost the cull more than one named as gone in the summary), no undo of what was done
  since it began (`FileActions.refusing`), and no listing but those of the folders it exports into, which show all of them at once
  (`halfway`). Those folders are looked up first on its thread and told to the viewer before there is a file in them, so that a
  tree leaves them out from the start. However long the batch then waits for its turn, it exports what the key was pressed on:
  the file ID of each photo, and the names in those folders, which stay taken (an undo may bring a trashed photo back), are read at
  once on another queue (`exportLooks`), and which photos have their RAW chosen comes along as a value, those a filter leaves out
  too (`ImagePipeline.rawChoices`). So the key's turn on the main thread looks at none of the photos, unless a relative target is
  a folder beside each of them. An undo that went past a batch which does not get on, and changes a folder that this exports
  into, ends it (`end(_:exportingInto:)`): what is there now would count as there already. What gives photos other names or writes into them,
  a print, and every other batch, is refused meanwhile (`busy`). Esc and a quit end it before its next photo, a full disk as
  well. Between two photos it waits while the viewer decodes or the user skims, as idle work does (`ImagePipeline.givingWay`;
  5 s at most, so that it gets on beside a key held down for long). Without that, a key held down right after a folder was opened
  found 79 % of its photos sharp instead of 86 %, and the photo it stopped at was sharp after 171 ms instead of 93
  (`pipeline --cold --trace burst`, 15 runs each).
  Release build at utility QoS, median of 9 in a row, 2,048 px and full size: JPEG of 24 MP 94 and 207 ms, HEIC of 50 MP 56
  and 250 ms, CR3 of 45 MP 90 and 301 ms, NEF of 46 MP 137 and 278 ms, PNG of 24 MP 173 and 283 ms; the ARW of 61 MP, which has
  no large JPEG and is decoded from its RAW data, 0.6 and 1.9 s. The JPEG takes 117 and 190 MB meanwhile and gives them back;
  Apple's RAW decoder takes 3.5 GB for that ARW (3.3 GB to show it).
  Without a recipe a sheet asks (`file.export`, `ExportForm`). It is made when it is asked for and gone with its answer, as
  only the closure that waits for that holds it. What the controls say is written as a recipe's text and read back by the
  parser of the keys, so the sheet cannot answer what a key could not say; for a size, a slot or a folder it has its own words.
  That runs for every letter typed (0.03 ms), so nothing in it looks at the disk: the new file is named as the recipe says,
  before a name that another file has gets its number (beside the photo itself it has one, as the photo's names are known:
  `FileOperations.exportName`), and only its folder is shown while the capture time its name needs is not known. The size and
  the name are read again after every event of the sheet's window (`NSWindow.didUpdateNotification`), as the notifications of
  the fields say too little and too much: a combo box tells of the rows that the arrow keys pass in its list as if they were
  picked, and nobody tells of a syllable while it is composed. Export reads them once more: an assistive app may set a field
  without an event. The slots are the config's of the moment, as Settings can be open behind the sheet. The answer is checked
  against what the sheet asked about (the photo, the folder's opening, the filter), because a sheet stays open for as long as
  it likes; the picks are read again. For the same reason a key's list of actions ends at this sheet and the rename sheet.
  Pop-ups and sliders take the keyboard only with macOS's Keyboard navigation on, which is off at first, so theirs are
  subclasses that always do. The rows are placed by hand, as Auto Layout took 18 ms more. Release build: 93 ms from the key
  to the finished sheet the first time, 63 ms after that; 20 ms of each is drawing it.
  Importing (#131, `app.import`) is not a file action of the viewer: a window of its own (`ImportWindowController`), built
  at the first ⇧⌘I, over four types of the core. `ImportSource` finds cards without touching anything else: the mount table
  names the volumes, DiskArbitration describes the local ones under `/Volumes` that no other person mounted, and only one
  that is no disk image and whose medium comes out, or that is exFAT or FAT, gets the one lookup for its `DCIM`. The window
  looks again when a volume comes or goes, and only while it is open. A card is read where cameras write (`DCIM`, the clip
  folders), a folder that somebody added whole; a folder is known by its device and inode, as every volume counts its own
  from the same numbers, and one that comes twice is read once, which is said. Where a file system has no bulk listing of
  its own (FAT; exFAT's driver is not published), macOS emulates `getattrlistbulk` and leaves out what it cannot look up, as
  on a damaged card, without an error: so the names that `readdir` gives are compared with each listing, and one that is not
  in it is looked up by itself, and is added or named. There is no kept listing: each plan, that of the window coming to the
  front and that of a press on Import alike, begins with listing what is ticked (30 ms for 10,000 files on the SSD), and the
  copier gets no other plan than the one made for the press. `ImportPlan` decides what is new and what each file is called:
  a shot's files (one stem in one folder) share the day of the oldest and, where that name is another photo's, one number. A
  file is there when the folder has its name, size and time; a size that several files of its kind have, or that is the only
  one of its kind, proves nothing, and then the first and last 64 KB of both are compared, once while the window is open.
  The names of folders, links and hidden files there count as taken. `ImportCopier` reads each file once and past the page
  cache (`F_NOCACHE`), which stays the viewer's: a reader for each disk that photos come from, up to four pieces of 8 MB
  ahead, and a worker that hashes and writes them into `.peekaboo-import` in the destination. The copy is flushed
  (`F_BARRIERFSYNC`), read back from the disk and compared with the hash of what was read, and only then gets its name by an
  exclusive rename (`FileOperations.renameExclusively`: on exFAT and FAT under the lock that every operation of Peekaboo's
  takes there), in folders made relative to the destination, which is kept open: once a disk is gone its path can lead to an
  empty folder on the startup disk; the folders that got something are kept open for their own flush at the end (`fsync`, at
  most 16 at a time: one renamed in Finder meanwhile is flushed too), and a full flush (`F_FULLFSYNC`) ends the import; what
  fails there, or a destination that is gone once it is done, is in the report. `fsync` stands in for either flush only where the
  file system has none (`ENOTSUP` and the like): after an error of the disk it can say that all is well. The open folder also
  tells a destination that somebody moved or renamed, which it still names and out of which it takes what has no name yet, from
  one that went with its disk. A lock on a file in `.peekaboo-import` keeps a second import out, and only who holds it clears
  what a crash left. A file whose size or time
  changed while it was read, a copy that differs and a name taken meanwhile are failures by name; a card that is gone, or a
  disk that is gone or full, ends its part of the import. Reads leave the access times on the card alone.
  Of two destinations the plan says for each file which one lacks it, and gives it one name for both: the one it has in the other
  place, unless that is another photo's here (a RAW keeps its name in a backup that is added after its JPEG was edited), while
  what neither has of a shot shares one number. The worker that hashes a piece
  writes it to both, one after the other, so a second disk costs its writing, flushing and reading back, and no second read of
  the card. `ImportDisk` says what a destination is on (`statfs`, and the I/O registry's drives: 0.5 to 1 ms each, on the
  import's queue, with every plan): the volumes of one APFS container are one space, two volumes of one drive are one disk, a
  server's and a disk image's drive is not known. A folder under `/Volumes` whose own volume is not the one there is none: it
  stayed on the startup disk when the disk went. The plan refuses what is no second place with what to do, and the copier begins
  only when both folders are still the ones of the plan (device and inode); one that ends then ends alone. The report says by
  destination what it needed and got (`ImportReport.places`), and the sentence that names both, or two disks, is made from that
  alone: every file on both, no part of a card unread, and both disks flushed without an error. The window says of a card
  what is new only by a plan for the places and the folder that it shows, and tells an import from what came after it: it
  knows the cards and places which that one was about, and takes a card that is mounted there again, and every one once the
  window was closed, for another card. A quit asks, stops the import and waits for it in
  `FileActions.FileWork`, and a restart into an update asks before its installer starts; a press on Import that still waits
  for a listing counts as an import for both. The main thread has the labels and numbers: the lists of files and the plan are
  made, and freed, on the threads that work on them, and the text of the report is made there, so that no turn of it grows
  with the number of photos (showing a report does with the files it names). What changes is drawn once, in a turn of its
  own, only the controls that say something else, never while somebody steps through photos (`isQuiet`) nor while the window
  is closed; so is the progress, twice a second (0.3 ms).
  Show Photos is on from the first photo that has its name: the copier knows the folders of the plan with one so far, by
  destination (`ImportCopier.folders(in:)`), and the button opens those of the first destination that still takes files, or in
  the end of the first that has everything; when none has, of the one with the most photos. Pressed again
  (`ViewerWindowController.open(imported:)`), it leaves a viewer that is on a photo of theirs and browses them, or a tree that
  lists them, as it is; folders that came since join them, around the photo on screen.
  Ejecting a card (`CardEjector`) is `NSWorkspace.unmountAndEjectDevice`, which ejects the medium with every volume on it, says
  so nowhere, and may take seconds or never return: on a thread of its own, one for each card, that nobody waits for. So the
  button names all of these volumes: those whose whole media in the I/O registry are the card's (`DiskDescription.media`: a
  card that is put in gets another number there, while the reader stays the same drive). They are looked up again when it is
  pressed, and before each try, so that neither a volume that the button did not name nor another card that came to its place is
  ejected, nor one that holds a destination, by whatever path. The number is the one that the row was made with (`Row.mount`), and
  it tells during an import, too, which cards are still in: at each mount and unmount, also with the window closed, `check` drops the row
  of a card with another one at its place, and says `taken out` in that of one without. The window first ends its own reading of
  the card (listing, comparing: one file at most is waited for, and no other card: `Reads`), then the app lets go of it
  (`App.letGo`): `CardWatch` ends its listing, the viewer opens nothing, or what it browses elsewhere, says which operation still has files
  there (`FileActions.using`, by paths: no disk is asked) and waits for sidecar writes. A card in use is tried three times, a
  second apart: Spotlight or a decode may just have a file open. One that is not mounted any more after an error was pulled out:
  its row goes, and nothing says that it may be taken out. If its medium is still in the I/O registry (`ImportDisk.isIn`), macOS
  has unmounted it and then failed: the row stays, with that error. Until macOS is done with a card, no plan reads it or takes a
  place on it, by whatever path (`ImportSource.place`). `ImportCopier.done` has the cards that an import is through with: after
  a card's last file, when all of them have their names, the folders are flushed and `F_FULLFSYNC` is asked for then, for the
  import goes on; an error keeps the card in until the report. A file that is on two cards is copied from the first: the plan
  knows which of them the other one waits for (`ImportPlan.relies`), and `Count.shared` has the window call them new there,
  never there already. What a row says after that is made from what was known of the card when the button was pressed; the
  report is not touched. `[import] open_on_card` makes a `CardWatch`, a second after launch or when the setting changes, and
  nothing without it: one observer of mounts, registered on a utility queue. A second after a mount it looks for cards there as
  the window does. A wake and a reader that is plugged in mount the same cards again, which macOS does not tell from a card that
  is put in: so each is remembered by its volume's UUID with the drive it was in, how long the Mac had slept by then
  (`CLOCK_MONOTONIC_RAW` less `CLOCK_UPTIME_RAW`) and its newest photo or clip. The same drive without a sleep since is a hand;
  otherwise only a newer photo is news. Each card is asked and listed on a thread of its own, so that one that is slow, or
  silent for ever, holds up no other; the listing ends with the setting, and before the card is ejected.
  The app then decides on the main thread (`AppDelegate.cameIn`, `ViewerWindowController.letsImportOpen`): open, say it in a toast where the
  viewer can be seen (`isViewerSeen`: the Space and the occlusion of its window), or be asked again in half a second. The window is ordered
  in without becoming key and without activating the app, below a key window that is not the viewer's
  (`ImportWindowController.Rise`).
  What was imported before is in a file of its own (`ImportRecord`), as the folders cannot tell it: 16 bytes for each
  copy, only ever appended to. 8 are of a hash of the destination and of the file's name, size and time on the card, 8
  of one of its content: no name and no path is in it, and what is damaged in it matches nothing. The destination counts
  by its volume's UUID, its inode and when it was made (all times without whole quarters of an hour, by which those of a
  FAT disk move with the time zone). A record of the photos alone would copy nothing to a disk that replaces a broken
  one; so what was in one To says nothing of another one, nor of a folder in it or around it, and one that is renamed is
  still itself. The plan asks it only for a file that To lacks (0.5 µs each, and 0.3 ms to read 100,000 entries, 5 ms
  for a million: so it never shrinks, and is read again for every plan). An entry that fits leaves nothing out until the
  content is compared. The first 64 KB of a RAW, a JPEG and a HEIF hold the time to a fraction of a second, the camera's
  serial number or the thumbnail (looked up in the corpus's files of five makers); those of a TIFF are nearly the same
  in every one, and a video or a sound may begin like another, so of all others it is the first, the middle and the last
  64 KB. That takes 6 s for 5,000 photos of a card that gives 90 MB/s: so the window shows the plan that the names,
  sizes and times give (`isUnread`, 60 ms after it opened), and then the one that has read, which is the only one that
  is ever copied. What was read, or could not be, is kept until that card goes; a folder that is added or another card
  interrupts the reading, which then goes on. The copier takes the same bytes from what it hashes anyway. It hands an
  entry over once the destination's folders are flushed and `F_FULLFSYNC` has returned without an error, at the end and
  at a file's end when a minute has passed (`keepsAfter`): a crash may cost entries, and then what was culled comes once
  more, but no entry is of a photo that the disk did not keep. A file that To had is not in the plan, or only for the
  second place, and is counted (`before`) apart from what is there; nothing that the window says is made from the two
  together. The other folders of To are not listed (they can hold any number of photos), so all that is said of such a
  file is that it is not found where it would go, and where that is (`beforeFolder`). Import Anyway asks for them by
  card (`Request.anyway`); its plan is never shown as what Import does, and what of it is left says which button goes on
  (`needsAnyway`). A later version's file is left alone, half an entry at the end is cut off by the next writer, and
  writers take turns (`flock`).
  Renaming (#125, `file.rename`, `batch.*:file.rename`) is another such job: the names are made off the main thread
  (`RenameTemplate.renames`: the capture metadata from the sweep's `CaptureIndex`, else `CaptureMetadata.read` for a
  file it has not reached), checked before any is made (`FileOperations.renameConflict`, by the name stem, which the
  listing pairs a RAW and a sidecar by: the check and the batch share one listing of each folder, `StemIndex`, plus a
  few `lstat`s a photo), then each photo and its companions are renamed with `renamex_np(RENAME_EXCL)`, never over
  another item, all of them or none (`renameGroup` gives the names back when one fails; what does not go back is a
  change of its own, which the next undo puts together), as one change of the undo stack (`.renamed`). A new stem must
  be free of any other image or sidecar in any letter case (`stranger`). On the way back only a taken name is in the
  way; a sidecar made since stays when it would become another photo's or cannot have its name. Whose a sidecar is,
  what stayed behind and what came beside a photo is asked of the listing's own rule in one place
  (`FileOperations.listed`, by `FolderScanner.images`), and told once the operation is done (`notes`); a batch lists
  its folders once more for it. Each photo's renames run on the queue of the XMP sidecar writes (`RenameGuard`), so
  that no write falls between a RAW's rename and its sidecar's: a write queued before has made its sidecar, which goes
  along (those on disk at that moment do), and one queued after follows its RAW. The marks set meanwhile stay above the
  batch on the undo stack, under the new names. A quit answers `terminateLater` until the photo at hand is whole.
  Until the listing after a rename, the viewer lists the files by their old names, and keeps all it knows of them
  (marks, tags, pixels) by those. `FileActions.current` says where a listed file is: `RenamesInFlight` is told of each
  one as it gets its name, and marks, tag reads, thumbnails, the AF point, the metadata window, a share, a drag or an
  open look there (one lock; the folder-wide tag read only for a file it does not find). A mark whose file gets its name
  while it is written is written once more where the file is by then (`FileActions.tag`). A photo that another app
  deleted and whose name the rename gave to another (`FileActions.gone`) is neither marked nor handed out: the file there
  is a renamed one by its volume and file ID, whatever its letter case, and not the photo (one `stat`, only while names are
  on their way). What starts from the listing is refused until it is there (`listsPresentNames`): another rename, a batch and a
  shuffled slideshow,
  as the companions and the taken names are the listing's, and the Trash, a delete, a move or a copy of a photo whose
  name was left or given to another (`FileActions.isListed`). An undo and a redo may put another photo back under a name
  that a renamed one is still listed by: they are remembered (`waitingUndos`), and each runs once the change before it,
  whatever it was, is done, and listed if it was a rename (`takeWaitingUndos`). While one waits, what starts from the
  listing is refused too; one that fails, and any other file action that goes ahead (`runFileAction`), drops the rest. So
  the names on their way are always those of one rename, batch, undo or redo. The listing
  always ends that: a folder that cannot be listed (it is gone, or may not be read) keeps its photos under the names they
  have now, but for one whose name another of them got: another app deleted it (`Rescan.kept`). The marks known of a photo that
  cannot be found stay. It takes the names in one
  turn (`takeRenames`), and the renderer and the compare panes keep the zoom, the rotation and the frame they show under
  the new key (`keepShown`).
  It follows each photo by its old URL (`ImagePipeline.setFiles(renamed:)`, one dictionary lookup per slot whose name
  is gone or another file's, only when renames are pending), a set's own files by `BrowseSet.following`, and the
  capture times by an alias to the entry of the old URL until the sweep's thread has moved it (`CaptureIndex.follow`).
  All that failed to decode meanwhile is tried again (`forgetFailures`): it may have been asked for by a name that was
  not its file's. A listing under way when the rename began is stale and made again. So the photo on screen keeps the
  pixels it had (a rename by another app is followed by file ID, and decoded again). The marks move by name
  (`PickSet.rename`), so the picks-only view keeps its picks through that listing; the names and URLs come made from
  the job's queue (`Renames`). Nothing of it is built or run at launch or on the navigation path: the sheet (an
  `NSAlert` with a text field) is made when asked for.
  What is read of a file by its name is the photo's that is listed by it, and a few listings later, once undos put names
  back, the name can be another photo's. Within one listing `FileActions.current` is exact: no rename gives away a name
  that a listed photo has left before the listing shows that. So a read that waits or runs while a listing takes renames
  is dropped, and made again where it is still asked for (`FileActions.reading(of:)`, by a count of those listings: the
  image list's pictures, tags, the AF point; the metadata window by the same count): two locks, no `stat`. A rename is done
  on disk a moment before `RenamesInFlight` is told, and in between the old name finds no file: who remembers what is read
  asks whether one is there when nothing is found (one `access`, by the name it was looked for: by now the file may have
  another), and else keeps what it knew (#264; the folder-wide tag read is told so by its `listxattr`). In the
  pipeline the file ID tells, with the size and the date (`FileStamp`, from the `stat`s that bracket every decode and
  every read of the metadata sweep; the key of the decoder's probes, which keep nothing when it is another one after the
  read), and a decode that began before the last but one listing with renames is made again
  (`ImagePipeline.mayBeOfAnotherPhoto`): the name may have been another photo's and be the photo's again between the two
  `stat`s. The sweep keeps nothing it read while names changed. The viewer compares what it shows with the listing by the
  same stamp (`isShowing`: numbers, no `stat`), and so does a folder's rescan (`Rescan.sameVersions`): a photo that an
  app saves as a new file has a new ID, also with the size and date it had: a new version of it, read once.
  QuickLook opens the name some time after it was asked, and keeps the picture for the file that had the name when it was
  asked, for the size asked for and across launches; no URL that names the file by its ID changes that. So the photos
  whose previews QuickLook is making when a listing with renames comes are not asked for again
  (`ImagePipeline.leftQuickLook`, filled before another rename can give a name away): until the app quits they have their
  own decodes only. When another photo did get the name within that request, QuickLook's own cache can keep the wrong picture, and a
  later launch show it as a preview until the screen tier lands.
  Saving the rotation (#126, `file.save_rotation`) is the one operation that writes into a photo. What to write is made from
  the JPEG's header alone (`JPEGOrientation`: its segments up to the first scan, every read checked, the file is not to be
  trusted) as a list of bytes and what replaces them (`ByteEdit`), which taken back is the undo. ImageIO, which reads the
  orientation for every decode, reads the turned header before anything is written: when it does not see the orientation
  meant, nothing is. The XMP is read that way too, inside a JPEG of one pixel: ImageIO takes a packet from a file without
  the `x:xmpmeta` around it that it wants of a packet alone, and one it cannot read at all is a refusal when it seems to
  name an orientation. The two bytes of an EXIF orientation, and its digit in the XMP, are written where they are: the
  inode, and with it the Finder tags, the hard links and the file ID all of Peekaboo goes by, stays, and once they are on
  the disk the name must still lead to that inode, else the bytes go back (most apps save by putting a new file under the
  name). A photo without one gets an EXIF segment, or a new first IFD at the end of the one it has (no offset in it changes,
  the maker notes' included), and the index of a multi-picture file is told that its first picture is longer; then what
  follows moves, so the file is written anew beside it and renamed over it (`FileOperations.rewrite`: copied with its
  metadata, on the disk with `F_FULLFSYNC`, and only while the photo is the file that was read, down to its status-change
  time). `fcopyfile` leaves out the access rules a file has from a folder and keeps those the new one got from its own, so
  they are set one for one, compared before the rename, and none are on the file while it is made. Each version has a date
  of its own, also on a card that keeps dates to 2 s, since every cache goes by it.
  On screen the pixels stay: the file turned by what the view had turned them by, and `ImagePipeline.take` gives the photo
  its new version and its decoded tiers the new orientation, decoding nothing, while the renderer takes the same turn off
  the view's own (`Renderer.imageTook`): the product of the two is the matrix it was, so the next frame presents the canvas
  it has. An undo is the same the other way, and what the user turned meanwhile stays the view's. A photo that was left and
  shown again before its file was written has no turn of the user's (`Renderer.isTurnedByUser`): nothing is taken off then,
  and the picture turns to how the file has it, by a frame of its own. The RAW of a pair keeps
  its orientation, so its tier does (`DecodedImage.turned`), and nothing is saved while it is on screen: composed on the
  JPEG's own orientation the view's turn would be one nobody saw. Marks and capture time go by the version of a file, and
  nothing of them changed: the photo's entries follow it in O(1) (`CaptureIndex.follow`, as after a rename), the listing the
  marks were read for has the new version too, and neither is read again, so a rating filter and a capture-time order stay
  as they are. That listing is as a rule the pipeline's own array, let go of for the change: one entry is written and no
  array copied. Until that turn of the main thread the photo stays the listed version, whatever a `stat` sees
  (`isBeingWritten`), or a look at it in between would decode it again and lose the zoom. The save is in the list of what
  runs, with the photo it writes to (`FileActions.InFlight`), and has its place on the undo stack from its start. The photo
  is not marked until it ends (`stillParts`): Finder tags set between the check and the rename would be gone with the old
  file, and those set beside a write in place can hold the main thread until the disk has it (2.4 ms, 1 ms into a sync of
  4 ms; 0.05 ms otherwise). A write in place raises no event on the folder; a new file is one listing. A tree's stream reports
  both, now and then in two parts (two listings, 50 ms apart). Each finds the photo as the viewer knows it.
  The cull counter
  (`★3+ 112 · ✗ 4210 · Picks 37/40`) comes from the same read: the attribute that says Pick also says Reject and the
  rating, so the read builds every marked file's marks and the counts (rejects, one per star level) off the main
  thread, sized once (0.45 ms for 3,750 marked files of 5,000), and every mark, undo or move
  updates them in O(1) (`PickSet`); the HUD reads the counts, it never walks the set. Auto-advance's key (`a`) flips a session flag that key handling checks (a plain culling key gains or loses
  its step there), instead of writing `[rating] auto_advance`, which would re-read the file and rebuild the keymap and
  the menu on the main thread; the keys it changes are those `auto_advance` would (a file of overrides' own keys and the
  user's lists ending in `nav.next` are exempt, recorded as the config is read, in loops it runs anyway). After a
  removal or a mark-and-advance the viewer goes on in `NavModel.direction`, which the scheduler already prefetches
  first (the ETA of the neighbour ahead is one interval, the one behind pays the reversal). A change of the set around
  the photo on screen (a removal, an undo, the picks-only view ending) is no step (`NavModel.reposition`: the direction,
  the rhythm and the A/B history stay), and Home, End and the jumps set the direction the way they move.
- Bursts (#106, `Bursts`): runs of neighbours in the browsing set that one camera (make, model, serial) took at most
  `[cull] burst_gap` seconds apart, by the metadata sweep's capture times (`CaptureIndex`, UTC when both photos give
  their offset, else the camera's clock). A photo not read yet, or without a capture time, is in no burst
  (`Bursts.State`): the burst view stops no step from it, nor a step to a neighbour not read yet (it may join), so the
  arrows never stop at a guess. Nothing is grouped until a burst key or the burst view asks; from then on a utility
  queue groups the set again (a walk, one lookup per photo) whenever it changes (`filesRevision`), a sweep batch lands
  (at most every 0.5 s) or the gap changes, one pass at a time, and the main thread keeps only the bursts' starts: a
  step (`Bursts.step`), the HUD's `Burst 3/7` and `nav.next_burst` are binary searches. The burst view does not change
  the browsing set (no `setFiles`, no slots set aside): next and previous are clamped to the burst on screen, so
  entering and leaving it lets nothing go. The prefetch windows reach only a few photos ahead, so the burst keys' targets
  are hinted (`ImagePipeline.prefetchHints`: the next and previous burst's first photos, two binary searches per plan):
  their screen tiers are planned after everything else, only once the photo on screen is sharp, the windows have
  nothing left and no decode runs, and kept while hinted, so `opt+right` lands sharp from anywhere in a burst without
  delaying a step. Its neighbours' HUD lines are drawn again only when a landing changes the bursts (`Bursts.isSame`,
  compared off the main thread) or is the first for another set.
  In folders merged by capture time (#205) a photo joins the last one its camera took,
  whatever other cameras took between them (`interleaved`: one more hash per photo, in the same walk): the bursts then keep
  their photos' positions burst after burst (`members`) and every question is asked of a photo's place there, and in the
  burst view the neighbours are the burst's own (`Bursts.neighbour`: the next, the previous and the next but one, however
  many photos of other cameras lie between): they are hinted, prepared on the GPU with their fit canvases and have their
  HUD lines drawn ahead, as the photos at ±1 and +2 are elsewhere, so a step costs what an ordinary one does. The
  pipeline goes by the same places there (`ImagePipeline.browsingOrder`, a `BrowsingOrder.bursts`): the prefetch windows
  and the sweep reach along them and do not wrap, and the ETA that says what a late decode is worth, what a full budget
  evicts first and what memory pressure keeps counts steps, not positions (by positions the windows decoded other cameras'
  photos, and the burst's next, farthest away, went first and was decoded again). While the bursts are being made
  (`.unknown`, milliseconds) no window is planned, no decode is dropped as late and no full budget evicts; memory pressure
  alone lets go by position. Any other set pays one optional closure per plan, late decode and eviction pass. A photo that
  leaves the set in that view gives way to its burst's neighbour
  (`Bursts.next`), one of those prepared, whether the app moved it or a listing comes without it; only the last photo a
  filter keeps gives way by position, to the whole set's. A merge that moves no photo sets no files, so its landing asks
  for the bursts itself; until they are made, those of the other kind
  count as none (`burstsAsMade`). A step from a photo in no burst counts places too, so the step back undoes the one that
  went to it.
- Slideshow (#123, `view.slideshow`): a main-queue work item every `[slideshow] interval` seconds runs an ordinary
  step to the next photo (`navigate`: the burst view's clamp, the filter's set and the prefetch as for →), so each step
  is a prefetch hit: at a step the rhythm the plan sees is at most 2 s (`NavModel` caps the interval it learns), within
  the 2.5 s screen horizon, so the next photo is decoded while the one before shows. The start plans forwards at once
  (`NavModel.navigate` with no move and a heading sets the direction alone), whatever the user did before, and a
  looping show hints the first photo while the last shows (`prefetchHints`). Shuffle puts the set in a random order
  from the photo on screen in place (`ShuffledSet`'s order, `ImagePipeline.permute`): every slot moves with its file and
  the lookup's names keep their places in its table (`mapValues`), so nothing is hashed or checked against a listing,
  every decoded photo stays (#149), and `nav.next` and the prefetch work unchanged; the stop is the inverse permutation
  (a `setFiles` only if a photo left the set meanwhile). Folder rescans compare a listing with the set in its order, so
  they wait while it is shuffled (held as during a file action's move, then run), and the set changes that cannot wait
  (a filtered set refreshed, a file action's late result, a file opened from Finder) stop the show first. While it
  plays, a `ProcessInfo` activity keeps the display awake; minimized or hidden, it stops. Off, nothing exists: no
  timer, no hint closure (unless the bursts installed one; the show's is taken out when it stops), and one nil check on
  a key, a click, a gesture and an action.
- Resume (#100, `[view] resume`): a folder opened again starts at the photo it was left on; a file opens as itself, and
  several folders opened together start at their first image and remember nothing. A position is the photo as it was
  (name, file ID, size, modification time), in one value of the app's defaults (`PeekabooResumePositions`: a compact
  encoding of at most 100 folders, the one left last first, 8.6 KB). The launch's first read of the defaults, before
  the first frame, decodes their property list: as a binary property list, 100 folders as dictionaries take 51 µs to
  decode, one `Data` value 1.0 µs (0.4 µs for none). A folder's key is its path, resolved as text (never
  `standardizedFileURL`, which asks the file system about a path in /private: 50 µs) and in one Unicode form
  (decomposed, as `URL(fileURLWithPath:)` spells it, since Finder hands a name stored composed as it is: 0.9 µs, for a
  path that is not ASCII only), after the volume's UUID for a folder in /Volumes (one `getattrlist`, 1.6 µs), so that
  two cards a camera names alike, mounted in turn at one path, are two folders. The folder is looked up on the thread
  that lists it (the launch's turn at launch, where listing 5,000 files takes 7.7 ms): reading the value from
  `UserDefaults.standard` (0.4 µs, registration domain, searched last), the key and a scan of the value as it is
  (folders compared as bytes, nothing else decoded) take 3.9 µs for the last of 100 folders, 11 µs the first time in a
  process (a launch's one lookup; the read 3.2 µs of it); a later open's main thread only hands the store's positions
  over (0.2 µs). The photo is found in the listing by one pass over its stamps: 0.7 µs for the 2,341st of 5,000,
  2.1 µs when it is not there, 4.4 µs when every file has one size and date (clones). The set then starts there, so the
  first decode is that photo's, and `show` posts the toast that says so after that photo's first frame (also when the
  app runs on, where the decode lands turns after the listing). Only that very photo counts: its file ID with its size
  and date, under its name or another (renamed), else its name with these two (copied back). A photo gone or edited, a
  folder renamed or moved, and another folder at the path (the next shoot imported into the same folder) open at the
  first image, and such a browse writes nothing until the user moves to another photo, so the position stays for the
  folder that was there; so does a file opened on its own (from Finder, Open Recent, a drop), which is not where a cull
  stopped.
  Remembering costs navigation nothing: `updateHUD` asks for a pause when the photo on screen is not the one remembered
  (one branch while a pause is awaited); the pause comes 2 s later at a moment 0.5 s after the last navigation, so
  never in a skim or between quick steps. Then the main thread updates the positions (2.6 µs; 5.5 µs the first time,
  which decodes the value: 4.4 µs for 100) and a utility queue encodes them (5.4 µs) and writes the value. The photo on
  screen is remembered also when the window closes (and nothing more while it is closed: only a rescan changes the set
  then), before another folder opens and at quit (written before the app exits); while a change waits, sudden
  termination is off (0.04 µs), so a logout asks the app to quit. Headless, launched with 5,000 photos left on the
  2,341st (15 fresh processes per arm, interleaved; launches come at ~70 or ~94 ms, nearly all at ~94 this time), the
  first frame came as on main: 94.2 ms against 93.5 ms (91.2–92.7 ms with no store or a store without the folder).
  Navigation's main thread is unchanged too: 2.2–2.7 ms a step 400 ms apart (1.1–2.7 ms on main), 0.52–0.71 ms in a
  30 Hz skim (0.41–0.67 ms), nothing written in either.
- Recent items (#100): an open is noted with `NSDocumentController.noteNewRecentDocumentURL`, macOS's list for the app
  (File › Open Recent, the Dock menu, Apple menu › Recent Items; Info.plist's document types include folders): a URL
  opened alone, else the folders among several. A note costs 0.04–0.15 ms of main thread (creating the controller
  0.03 ms) and runs at the viewer's next pause, after the open's first frame, for as many URLs as the list keeps
  (`maximumRecentDocumentCount`, 10 by default): of 200 folders opened together, the last 10, never 200 notes in one
  turn. Reading the list costs 1.4–12 ms, so only
  File › Open Recent reads it, when it opens (its items are made then: the name, with its folder's when two share one,
  the icon, then Clear Menu), and its delegate says it has no key equivalents, so AppKit never fills it to search one.
- Image list (`view.image_list`, `t`): a view-based `NSTableView` at the right edge (240 pt), built the first time it
  opens (first open on 5,000 images 11–21 ms, half of it committing the new layer tree). When it was open at the last
  quit (`PeekabooImageListOpen` in the app's defaults, one flag read when the viewer is built), the viewer view keeps
  its width for the first frame and the list is built in a main-queue turn of its own once that frame is on screen and
  the image there is sharp, or its sharp tier failed or waits for the file to settle. Launched without a document, the
  empty window's first frame is as soon as with the list closed (41.6 against 40.9 ms cold, the list 5.5 ms after it;
  built ahead of the window, it had delayed that frame by 7 ms); with a 24 MP photo, the first frame's turn costs the
  same and the list follows 7 ms after the sharp tier. Rows have a fixed height and are layers (thumbnail, name, ⚑; in a
  set of several folders the name carries its folder's, as in the HUD; the name and ⚑ are drawn on the main thread in
  the commit: drawn asynchronously, a name at 2× went to Core Animation's drawing queue and the commit waited for it,
  1.5 ms per screenful scrolled, #201), so only the rows on screen exist (with the row a step needs next, below) and are
  reused (18 row views for 5,000 images). The list follows the viewer from `updateHUD`. It holds no copy of the browsing
  set: it reads `pipeline.files` when a row needs it and tells a new set by `ImagePipeline.filesRevision`, so a file
  restamped in place stays an O(1) write (a second owner of 50,000 files made each one copy the array, 0.63 ms) and a
  replaced set is freed by the pipeline's releaser, never on the main thread (5.7 ms for 50,000). A reload makes every
  row in view anew, their names drawn again: 12–14 ms of main thread with the display pass and the commit. So a file
  that leaves the set or comes back (a file operation on the photo on screen, its undo, a step on from an un-picked
  photo in the picks-only view) moves one row (`NSTableView.removeRows` / `insertRows`, told by the viewer with the
  revision it applies to): 2–3 ms, NSTableView's, where the reload had made a move cost 17.3 against 4.8 ms closed. A
  set an open brings (another folder, a photo of one) waits while the viewer decodes its image and is reloaded once
  that image is sharp, in a turn of its own (the rows of the set before take no click meanwhile): reloaded at once, it
  had put the first frame of another folder at 25–27.6 ms against 9.6–9.9 ms closed. Another set with the same image
  on screen (a rescan, the picks-only view) reloads at once, and the rows the user scrolled to stay where they are,
  also when files come in above them or the file of a row in view leaves: the first row in view still in the set (from
  the first one the title bar leaves uncovered) keeps its place, as the rows in view do when one row above them moves.
  A change of image changes layers alone in its turn (#162): the highlight is the row view's own layer, so the row
  before hides it and the new one shows it (`ImageListRowView.showsSelection`), and NSTableView's own selection, which
  VoiceOver reads, follows once browsing pauses, with the window's title (its change costs 0.13 M instructions with
  the two rows' display and the commit). At the edge of the rows in view the step also scrolls by one row with the
  layers alone: the table holds a row on each side of the rows on screen (`ImageListTable.visibleRect` reaches a row
  beyond the clip view's), so the row a step brings into view was made and drawn in an idle turn, and asked for its
  thumbnail then (usually made by the step: none starts while the image on screen decodes), and the clip view's layer
  moves the rows (`sublayerTransform`), committed with the step's frame. A turn that makes a screenful of rows (the
  first layout, a reload, a far scroll) holds no row beyond them, and a later turn makes that row only once the image
  on screen is the first or the last row in view or next to it (`nearsEdge`): never while a far jump's image decodes
  (the list's screenful there would drop it), nor after a reload that leaves the rows scrolled away from the image on
  screen. After a reload it costs as much as a row on screen (3.3 M instructions, its row view and cell made anew, as
  a reload makes them all). The clip view makes
  the same scroll in the next turn and the transform goes in the same transaction, so that no frame shows anything
  else; the table makes the next row ahead then (`catchUp`). AppKit's scroll costs 0.8 M instructions even when it
  brings no new row (the clip view's bounds, the scroll view's edge indicators and overlay scrollers, the tracking
  areas, the layout of the views in it) and 1.5 M with the row it makes and draws, 1–1.5 ms on an efficiency core. With
  it and the selection in the step's turn, a 3 Hz step with the list open cost that turn 2.15 M instructions (the
  self-test headless, median of 78 steps), against 0.59 M now; the navigation's turns together cost about the same,
  4.18 against 4.23 M (the scroll's own turn commits once more). A click, a reload, a file that comes or goes and the
  list's other scrolls make the clip view's scroll first. A row farther away (Home, End, `[` and `]` past the rows in
  view) is only selected in the navigation's turn, and the list follows in a main-queue turn of its own once the image
  is sharp (or cannot be opened), also
  through a new set that keeps that image on screen meanwhile: tiling and committing a screenful of rows in the turn
  had made End and Home cost 8.8–9.3 ms against 3.0–3.6 ms closed, and an undecoded photo's first frame 1.3–2.4 ms
  later. Pick flags are looked up anew in every row the table holds, those prepared out of view too, when the picks
  change (the viewer's `picksRevision` moves when a file is flagged or unflagged, a folder's tags are read or the
  picks are forgotten, not when a tag read finds what was known), never at a step. AppKit's selection rendering is off
  (`selectionHighlightStyle = .none`, the row's own layer shows it): with it, every change of image cost the display
  pass 0.13–0.17 ms and the commit 0.2–0.7 ms more. The table never takes the keyboard focus and
  handles a click itself (it navigates at mouse-down; no selection tracking, no type-select). Opening or closing it
  resizes the viewer view, and the image refits from the tier on screen (a toggle 2 ms; nothing is decoded again).
  Its thumbnails are described below.
- Thumbnails (`Thumbnail` makes one, `ThumbnailLoader` decides which and when; the image list's and the grid's, #115):
  pictures of the photo's shape, as large as their box holds (`PictureBox`; the list's is 96×96 px, twice the row height,
  the grid's 296×256 at 160 pt and 2×; a small photo's is scaled up), 8-bit BGRA in Display P3, which Core Animation composites and `TilePainter`
  copies as it is. The loader asks: the view says which photos it wants, the most wanted first (`wanted`: the rows the
  table holds, those on screen and, once the image on screen is next to their edge, the row on each side), and when that
  may have changed (`refresh`: one look per run-loop turn, however many rows moved). Each photo has up to three steps,
  and no photo has its second before every photo wanted has had its first:
  1. *first*: a tier the viewer holds (the smallest that covers the box, if a thumbnail can be drawn from it: an HDR or
     half-float tier, `[decode] hdr`'s or a half-float OpenEXR's or TIFF's, counts as none; one more than four
     times the thumbnail is first reduced by averaging up to 4×4 samples per block: 0.6–0.9 ms for a 15–24 MP screen
     tier at 96 px, 5–6 ms at 296 px, where CoreGraphics' filter over every pixel took 25–55 ms), else the smallest
     rendition in the file: JPEG EXIF
     thumbnail 0.3–4 ms, its letterbox trimmed, HEIC thumbnail item 1–3 ms, RAW preview 11–33 ms, a CR3's container
     rendition 8–13 ms;
  2. *better*, when that had under 0.7 of the pixels the box needs: a larger tier, else the smallest preview a camera
     appended to its JPEG (MPF) that has them and the photo's shape, 4–5 ms for 1620×1080 at 500–700 KB;
  3. *decode*, for a file with nothing (larger) in it: the image through the viewer's own decoder at the smallest size
     that will do (`ImageDecoder.reduced`; CPU at 296 px: 24 MP baseline JPEG 7–12 ms, progressive 34 ms from its DC scan,
     HEIC 5–9 ms beside the HEVC engine, PNG 74–200 ms, WebP 317–370 ms; 3.5 to 16 times less than ImageIO's own
     thumbnail for a baseline JPEG, 6 times less for HEIC and AVIF, a third less for a colour PNG). ImageIO's thumbnail
     makes the others: those the decoder's paths would decode twice, finding out that they cannot use the first (grayscale
     and interlaced PNGs: 24 MP 116 instead of 239 ms), and JPEGs the hardware does not decode (CMYK, 12-bit, arithmetic
     coding, unusual chroma), TIFF and the like.

  The first two run on a utility queue, two at a time, none started while the image on screen decodes or the window is
  closed. A decode is only the pipeline's idle work (`runWhenIdle`), at most two handed over: one at a time on a thread of
  its own, once nothing is queued or decoding and the plan after the last decode has nothing more, never in a skim, never on
  the hardware engines beside a sweep job; a tier that lands meanwhile is used instead. The preview sweep and these
  decodes give way to each other (`DecodeScheduler.idleGoesFirst`, `sweepMakes`). A decode of a file the sweep has queued
  (its next 24) waits for that preview instead of reading the file too, and for the 20 ms after a step in which the sweep
  is left out of the plan (`Plan.sweepFollows`) every decode does; while any other runs or is next, the sweep starts nothing.
  The kernel holds back the reads of a utility thread, one by one, as long as another reads, and beside the sweep QuickLook's
  processes always do: of 19 rows of 71 MB TIFFs the first had come after as much as 10 s, the last after 13. Asking the
  disk for the whole file ahead (`F_RDADVISE`), which is not held back, filled those rows in 1.5 s instead of 2.5, but the
  next photo came 10 ms later for it; as it is, a decode that runs when the user moves on still gives way to the viewer's
  reads. While the image on screen decodes, they are held where they are queued (`holdsIdleWork`: a lock to hold, one to
  let go; a closed window holds none, as a print goes on without it), and a submission wakes the
  threads only when the idle thread waits and may start it: taking 17 waiting decodes back and handing them again, each
  with a wake-up of the ten decode and sweep threads, had cost every click on an undecoded row 0.24 ms of main thread (up
  to 0.6 ms); now 0.01 ms. Decoded beside the prefetch, they had made the next HEIC's screen tier 26 % later on the corpus
  (44 against 35 ms); now it is 38 against 33 ms, and 21 rows of HEICs the viewer holds nothing of are filled 0.5–0.6 s
  after a jump there. On the main thread a refresh costs 0.15 M instructions with 375 photos wanted, all held (0.20–0.23 M
  with none), and a picture that lands some 5,000 whatever their number: each step's place in the list of what is wanted only
  moves on. That is why `Wanted` is the browsing set and ranges of positions (375 `ImageFile`s copied into a list cost
  0.14 M alone), why the viewer is asked for a photo's tier with its position (by name alone, a photo in one of 200
  folders with the same names in each cost 103,000 instead of 3,400), the cache a dictionary by file identity, date and
  size (as many look-ups in an `NSCache` took 0.97 M), and why a rename keeps a picture while a file written in place
  gets a new one. A file that cannot be read is tried once per version; one that is not there is not remembered, and
  where the photo is wanted under another name by then (another app renamed it while the job waited or ran) it starts
  anew with that. The cache is bounded in bytes (the list's: 32 MB, some 1,300 rows), the photos wanted longest ago let
  go first, those not wanted now under memory pressure and all when the list closes, freed off the main thread.
- Thumbnail grid (`view.grid`, `shift+t`, #115): a window of its own (`GridWindowController`), made the first time it is
  opened. It has no set, position or marks: it reads the viewer's (`pipeline.files` when it needs them, `filesRevision`,
  `pipeline.index`), and a key or a click there moves the viewer. So nothing done in it can be about another photo than the
  one with the border, or those selected. A click names the photo that the tile shows, and is looked up by its path in the set of now.
  - *Rows.* A layer for each row of photos (`PhotoTiles`), its contents one opaque BGRA `IOSurface` with a Display P3 tag,
    painted by `TilePainter`. There are layers for the rows in view, two the way it goes and one behind, whatever the
    number of photos, and a scrolled frame that brings no row into view does nothing but move the clip view. Rows ahead
    are painted on other threads, and not at all while the page jumps by more than is in view (the scroller dragged):
    the next jump would throw them away, so they come once it has stood for 35 ms. A row that comes into view with
    nothing to show is painted in that turn, all such rows at once on every core, so no row in view is ever blank or
    another set's. A painting overtaken by a newer one is thrown away. Surfaces are used again once the window server
    has let go of them (`isInUse`), at most three pages of them and the page in view; a row beyond the view that there
    is none for goes blank and is tried again 8 ms later.
  - *The viewer first.* With the viewer in front a step only moves the border's layer. Another set or a scroll to the
    border waits until the photo is sharp, then has a turn of its own, and the loader rests meanwhile. In front, the grid
    does all of it in the turn of the key. Covered by other windows, minimized or hidden with the app it paints and loads
    nothing, and catches up when it shows again or gets the keys.
  - *Places.* When the set changes (a filter, another order, a rescan, the Trash and its undo) the border keeps its place on
    screen, or the first photo in view that is still there when the border is not in view. Then, and when it opens,
    the page lands on a whole point: at one pixel a point, the middle of the window can be between two, which would blur
    every name.
  - *Sizes.* A size change is laid out in the turn of its key, around the photo with the border, the first one in view or the one
    under a pinch. Where that photo stood on the screen is remembered (`Stay`) until the page is scrolled or the border moves: in
    and out again ends where it began, at the ends of the page too, where the photo cannot stand still. A window of another size,
    another set or the whole set in view may bring the border into view or take it out: then the photo that stays is chosen anew,
    while a size alone goes on with the one it has. Scroll bars that take room (where a mouse is attached, or if they always show)
    are laid out for before AppKit puts one there: the rows have the whole width if all of them fit in the window, else the width
    beside a scroller, and no cell is wider than that. To follow AppKit's own width went round for ever in a window where a scroller
    makes the cells small enough to do without one. The rows in view are painted in that turn with the pictures there are, whatever
    their size. To scale them smoothly would be most of its cost, so that turn takes the nearest pixel (0.4 instead of 3.8 M
    instructions for one from 160 to 200 pt; Core Graphics takes 2 for the nearest pixel), and the next one paints these rows again
    on other threads. It takes 2.5 to 4.5 ms in a window of 1728×1080 pt at 2×, 4.3 to 6.2 ms in one of 2560×1440 pt (102 M
    instructions there at first, 25 now). A row is painted by one thread: parts of rows, two a core, made the turn on the larger
    window 1.6 to 2.4 times as long (all surfaces are new in it, and threads that write to one for the first time seem to wait for
    each other in the kernel). Those of the size before are let go on another thread after it, which was up to 1 ms of it. The loader keeps a
    picture while it has nine tenths of the pixels of its new place and less than twice as many a side, so nothing is read twice on
    the way there and back, nor a file again for a larger box once it had nothing large enough: that is decoded. One that is too
    small goes on to a better one at once, never back to the preview in the file. Rows and pictures ahead go by points and by bytes,
    not by a number of rows: ten rows of 512 pt would be 210 MB on a large screen. The whole set in view (`zoom.fit`) is a state,
    not a size: each new layout asks for the largest whole number of points that fits (`TileLayout.side(fitting:in:)`).
  - *Bursts.* Capture times are read of every folder anyway (the metadata sweep); what the numbers add is the walk over them (1 to 2 ms for
    5,000 photos, on another thread), begun in a turn after the one that opens the grid. The tiles ask for the bursts as they are painted and show
    none while there are none; when they come, only rows whose cells differ are painted. In the next set each photo has the number of the one
    before until the new ones are there, so a filter does not make them blink. Closed or covered, the grid asks for nothing.
  - *VoiceOver.* The page is a list whose children are the cells in view, made as VoiceOver asks for them: a photo keeps its element
    while it stays in view, and there are none for the thousands beyond, which the keys and scrolling bring into view. What is said of a
    photo is one function for the grid and the viewer (`stateInWords`). That others came into view, and that the focus is on another
    photo, is told once the page rests, and only while VoiceOver runs.
  - *Context menu.* Built at the click by one function for both windows (`contextMenu`), it holds what it is about: the photo or those
    selected. Its items run on that or not at all, as another photo may be on screen by then (the slideshow, a script). A key opens it
    beside a photo it is about, which need not be the one with the border.
  - *Selection.* A bit per position (`PhotoSelection`, owned by the pipeline, which moves it with the set). The window decides
    what a gesture does to it, the page (`GridPage`) only what the gesture is, by the views' own mouse events: no loop of its
    own waits for the button, so decodes, folder events and commands go on while a rectangle is drawn. A press moves the
    border at once and lets nothing go; that a click does, when the button comes up where it went down. `onSelection` turns a
    key's actions into `batch.selected:` ones in one place, for keys, menus and commands alike, so that no action can fall
    through to the photo with the border. A batch holds the photos as they were listed when the key was pressed and compares
    each one's size, date and file ID with the file at its turn (`requireAsListed`, a `stat`).
  - *Handing out* (`Action.handsOut`, `FileActions.handOut`). What goes to other apps is compared the same way on a queue of its
    own, all of it before anything goes, so the main thread neither waits for a drive nor gives a file that is another one by
    then. The last copy asked for counts, and what another app copied meanwhile. The apps of Open With… are asked for by kind of file,
    those of a single photo by the file. What is known then goes on from the run loop, not in a block of the main queue: the menu of
    apps, the question before many open or the share picker would hold up that queue until it is answered, and with it the
    thumbnails and the files of a copy.
  - *Many files on a pasteboard* (`FilePromise`, a copy and a drag alike). To write 5,000 file URLs takes 360 ms of CPU, and a
    drag writes them as it begins. Promised they take 30 ms (500: 4–7 ms), but may not stay so: another process that asks for them is
    answered one at a time, and the system gave up at 73 of 5,000. So they are given right after, through the pasteboard's own
    items, a millisecond in a turn of the main queue (500 in 70 ms, 5,000 in 0.8 s), until something else is copied.
    Not on another thread: AppKit guards no pasteboard, and one that gave them put files on a newer copy or crashed the process, on
    slow cores alone. Nor by a timer, which macOS slows down for an app behind others. Up to ten are written as they are, like one.
  - *Drag out.* The page tells the window that a photo is pulled (4 points, nothing held down) and begins the drag when it is known
    what goes, a millisecond or so later, from the newest event of the mouse; let go before that, nothing happens. Pulls have
    numbers, so that what a slow drive answers for one that was let go does not go with the next. A double click acts as the button
    goes down, since the viewer is not to wait for it to come up; a press with ⌘ or Shift is no part of one, so that what was just
    picked can be pulled out at once. The picture (`DragPile`) is one image for all, drawn on another thread from the thumbnails
    the tiles show; AppKit draws the number. The mask is a copy for others and nothing within the app.
  - *The way back* (`select.again`) is a ring of eight selections (`SelectionHistory`, the pipeline's): letting go of 100,000
    photos keeps 12 KB of bits. The bits alone, moved along with the set as the selection is, for as long as the set is the
    pipeline's own array: a second reference to that would make a photo that leaves it in place, as a step off one that the
    filter no longer keeps does, copy it all. Only a set that was replaced is held by the bits made in it, and the photos are
    looked up in the present one, by the names the app has given them since, when they are asked for.
  - *Whose version.* `OwnVersions` knows what the app and the commands of a batch made of files, one version (size, date, file
    ID) to the next: a photo that was selected as the one is selected as the other. What is seen of a file while its command
    runs is no version of it.
  - *The number selected* is a box in the grid, set in the turn of the key: a title costs 2–4 ms, is cut short in a small
    window and is not there in full screen. The title follows 0.15 s after the last change, never while a rectangle is drawn,
    and VoiceOver says the number then.
  - *Scroll view.* It starts one point below the title bar: touching it, every scrolled frame costs 0.74 instead of 0.37 M
    instructions, for the bar follows what scrolls under it. `prepareContent(in:)` hands AppKit the visible part alone,
    or it draws ahead by itself.

  Main thread, release build, headless, 1728×1080 pt at 2×, 5,000 photos, median, with the commit of what changed: a step
  0.41 M instructions with the grid closed (as without any of this: 386 k against 386 k in another harness, 3 runs a side),
  0.50 M with it open behind the viewer, 0.49 M in front, and 0.77 M to the next row where that scrolls, being a step
  and a scrolled frame. A frame scrolled by 10 pt 0.36 M, 80 pt 0.45 M, 250 pt 0.54 M, by 1.4 screens (dragging the
  scroller) 4.9 M and 1.0–1.1 ms, 1.2–1.4 at the 95th percentile, with every row painted in the turn. With the turns that
  finish paintings and take in pictures, a frame has 0.5, 1.4, 2.2 and 6.2 M in all, and 0.5, 1.5, 2.5 and 7.1 M in a tree
  of 200 folders. The first opening takes 22 ms (19–35; 17–20 of CPU time, the window and Core Text's first line), a later
  one 3. It has no picture in its first frame; the 70 the viewer holds come 3 to 40 ms after it. Surfaces take 37–45 MB at
  rest and 111 in a scrub (2560×1440 pt: 72–92 and 216), let go a second after it; pictures up to 128 MB, all of them gone
  when it closes. A page nobody has looked at has a picture of each of its 70 photos after 1 s for camera RAW files, 2 for
  HEIC, 4 for 24 MP JPEGs with no thumbnail in them.
  Copying the pictures into the rows by hand instead of with Core Graphics made a page 0.05 ms faster of 0.57: not done.
- Face zoom (#105, `zoom.face`, `[view] face_zoom`): Vision's face rectangles (`VNDetectFaceRectanglesRequest`) on the
  screen tiers the pipeline already holds of the photo on screen and ±2 (`FaceIndex`), each as the pipeline's deferred
  idle work (`runWhenIdle(deferred:)`: it never starts beside a decode, one that runs when the user moves on finishes
  beside the next photo's decode, and it starts after the image list's thumbnails, unless these wait for the preview
  sweep; while it waits it does not hold the metadata sweep back), only while the photo on screen is sharp and the user
  does not skim (searches still waiting are dropped then, and those of photos left behind, or of a file written again),
  once per file version (`FileStamp`, 512 files kept).
  The image is the tier's pixels in place (a `CGImage` over the buffer, an IOSurface locked read-only), with its EXIF
  orientation, so the rectangles are in the picture as shown; the renderer maps one through the user's turns and flips
  (`Renderer.zoom(toRegion:)`). 8–15 ms per 3456 px screen tier on the M4 Pro, median 12 ms (`peekaboo-bench faces`, 19
  files; a portrait of four 13 ms), on a utility thread; the first search of a process loads the model, 0.1–0.5 s.
  Vision's default compute device for it is the Neural Engine (default and pinned to the ANE: 12.4 and 12.3 ms per
  search; the CPU 24 ms, the GPU 15 ms), so it does not take the GPU from the renderer: a 120 Hz GPU load beside back
  to back searches has the same p99 and longest frames as without (5 interleaved rounds: GPU time p99 7.3 / max 7.4 ms
  against 7.1 / 7.1 alone; pinned to the CPU, a search would cost twice the CPU time for nothing). Vision keeps the
  model and its buffers resident once loaded (a stand-alone process: +165 MB right after the first search, +60 MB two
  seconds later), which the next search needs to stay at 12 ms.
  Vision is not linked: `dlopen` and the Objective-C runtime at the first search, since a linked Vision (CoreML, Espresso
  with it) loads before `main` at every launch (+0.34 ms exec → main, median of 60 interleaved runs of a stand-alone
  binary). The main thread pays a few lookups per decode (5 slots, a dictionary) and nothing per navigation: the
  self-test's steps through 64 photos (a quarter of them portraits, 48 searched), 8 rounds interleaved with main, take
  as much main-thread CPU from one step to the next (3 Hz: 1.91 ms from a performance core, 3.71 from an efficiency
  core; main 1.91 and 3.84), with no stale step and the same hits. A key pressed before the faces of the photo on screen
  are found searches at once (user-initiated) and zooms when they land.
- AF point zoom (#117, `zoom.af_point`, `AFPoint`): the maker notes ImageIO does not read, parsed by Peekaboo: Canon's
  `AFInfo2` (CR3 through the `moov` › Canon `uuid` › `CMT3` boxes; CR2 and JPEG through EXIF), Nikon's `AFInfo2` of
  version 03xx (Z 5, Z 6, Z 6II, Z 7, Z 7II, Z 50, Z fc, Z 30; not the later 04xx of the Z 8, Z 9, Z f, Z 6III, Z 5II
  and Z 50II) and Sony's `FocusLocation` with `FocusFrameSize`; EXIF's `SubjectArea` (iPhones) is the probe's
  `CaptureMetadata`. Read only on the key's first press on a photo, on a user-initiated thread (a press while it runs
  waits for it; one that takes over 0.15 s says so), with `pread`s bounded by the file (every count and offset checked,
  at most 256 KB a read, 64 boxes or JPEG segments, 1,024 entries an IFD); the answer is kept per file version (512
  files). On the corpus a CR3 takes 16 reads of 9.7 KB (NEF 12 of 1.9 KB, ARW 11 of 2.0 KB): 0.06–0.07 ms cold (a fresh
  APFS clone), 0.02 ms warm; the key's `perform` costs the main thread 0.02 ms and the zoom lands 1.4–3.5 ms later
  (medians of 10). The area is mapped through the EXIF orientation into the picture as shown and zoomed with the face
  zoom's `Renderer.zoom(toRegion:)`. Nothing of it runs at launch, in the probe or while browsing: the self-test's steps
  take as much main-thread CPU as main's (6 rounds interleaved, 3 Hz: 1.87 ms from a performance core, 3.36 from an
  efficiency core; main 1.81 and 3.38).
- Compare (#104, `view.compare:2` / `:4`, `ComparePanes`): 2 or 4 consecutive photos, each pane a `CAMetalLayer` with a
  renderer of its own, inserted under the HUD's layer (and a black layer behind them, for the gaps) when the mode
  begins; nothing of it exists before, and the single view's renderer keeps its state and draws nothing meanwhile
  (its neighbours and canvases are trimmed). The selected pane is the pipeline's current file, so navigation, marks,
  file actions and the HUD line work unchanged on it; moving past the last or first pane moves the panes by one, and a
  photo that stays in view keeps its renderer (texture, pyramid, canvas) and only moves its layer. Each pane renderer
  keeps two GPU images (`Renderer.preparedLimit = 2`): the one it shows, and the photo a slide by one would bring into
  it (the next photo in the first pane's renderer, the previous one in the last pane's: `prepareIncoming`, made off
  the main thread with its fit canvas, as the single view prepares its neighbours), so the step that slides makes no
  GPU image; the panes never evict each other's, nor the single view's LRU of 4. The controller zooms and pans the
  selected pane's renderer through the same code as the single view; before each frame the others `follow` its
  `sharedView` (zoom mode and the centre relative to the image size; a pane whose photo has no pixels yet keeps it for
  them), and its gesture state, so the gesture path and the refine run in every pane. A frame re-rasterises at most
  `Renderer.canvasesPerFrame` (2) canvases, the selected pane's first: the other panes draw the gesture path in it
  (`Renderer.defersRaster`) and their canvases one display refresh later, so four panes settling at once (entering,
  a zoom settling at fit, a resize) never put more GPU work in one refresh than half the view's area of canvases. The
  HUD's boxes, laid out for the whole view, are moved to the selected pane's bottom-left corner, and the selection is
  four boxes along its edges in the same overlay, so a step commits no Core Animation layer unless the panes move. A
  frame draws only the panes whose picture changed (the selected one, the one it left, a photo coming in, a follow
  that moved the view, a level or refine its renderer asked for): a pane that only moved keeps its last drawable. The pipeline treats the other panes' files as visible
  (`setCompared`): screen tiers right after the current one's, gating prefetch, pinned like the current file; with the
  view beyond the screen tiers, their full tiers after the current one's, as many as `fullBudget` holds (a RAW's
  full-size JPEG first, #97). Navigation outside the mode pays one optional check per `renderer` access and frame.
  In the burst view of folders merged by capture time (#239) the panes hold consecutive places burst after burst
  (`ComparePanes.Order`) instead of positions, so a step goes to the pane beside or to the photo that slides in, as in a
  folder of one camera: what the pipeline is told to decode (`files(showing:in:)`, the hints), what the renderers prepare
  and what replaces a photo that leaves (`Order.next`) ask the same order. A photo in no burst has its place there like any
  other; one whose time was never read is among the last until it is. Everywhere else the order is the set's. While the
  bursts are being made again, the panes go by the photos around them in the last ones (`held`: a screenful on each side,
  those still in the set), so a pane changes only when its photo left; if that takes more photos than those, it stays empty
  until the bursts land, which then move the panes as far as they must, and a step to a photo not known yet waits for them
  as a burst key does (`pendingBurstStep`). A photo that leaves is remembered with what was around it (`left`, the last
  64), so an undo puts it back there at once; one not remembered goes where its position fits. When the set or the order
  changed, in any folder, the photo on screen keeps its pane; if it left, the first of the panes' photos still there leads.
  A step's key in that view (four cameras, 5,000 photos; main-thread instructions, release, headless, medians of 3 rounds
  interleaved with the build before) takes 0.69 M when the panes slide and 0.49 M within them for 2 panes, 0.79 M and
  0.56 M for 4 (0.81 and 0.78, 1.25 and 0.54 M while the panes went by the timeline); in a plain folder of 5,000 photos
  0.64 and 0.46 M, 0.73 and 0.51 M, as before to 3 %: an unchanged set costs one comparison (`Order.revision`). Fifteen
  steps on from the panes' end decode 15 photos sharp there, with 2 panes, with 4 and in the single view (59, 67 and 58
  while the panes and the windows went by the timeline).
  Measured on M4 Pro (release, headless, ≥ 85 % idle, interleaved with the build before these changes): entering
  takes 1.5 ms of the main thread for 2 panes and 1.5 ms for 4, leaving 0.5–0.9 ms; a step within the mode 0.32 ms
  on a performance core and 1.07–1.14 ms on an efficiency core (before: 0.38–0.44 / 1.29 ms; the single view's step
  in the same runs: 0.26 / 0.82 ms), of which a Core Animation commit for the selection's border layer was 0.12 ms,
  now drawn in the frame. GPU per frame of every pane together (`peekaboo-bench render`, 3456×2234 split, 24 MP):
  present-only 0.25 ms (2) and 0.34 ms (4), 100 % 0.34 / 0.36 ms; a settle frame at fit 2.1 ms (2) and 2.5 ms (4,
  spread over two frames; 3.9 ms at once), against 3.1 ms for the single view's in the same run.
  *The selected* (#115): from the thumbnail grid with two photos or more selected, the steps go through these alone. The
  pipeline holds them as a third order beside the set's and the bursts' (`subset`, `BrowsingOrder.subset`), never as a list: a
  `PhotoSubset` is the selection's bits and how many photos come before each 64 positions, so a photo's place among them is
  one sum and the photo at a place a binary search. `neighbour`, the prefetch windows with their previews, the A/B partner,
  the panes (`ComparePanes.Order`), the lines drawn ahead and the photo that takes over from one that leaves all go by it, so
  that the next one, hundreds of files on, is decoded and drawn ahead as a neighbour is. Its bits move with the set; a photo
  that leaves is kept aside (`away`) and is one of them again when it comes back. A photo is the file of its name, saved anew
  too, unless the set had that file by another name: then another photo took the name. One whose name is gone or taken is
  looked for by its version (`FileStamp`), as another app may have renamed it: one pass over the set, only when one is missing.
  Compare mode over the selected is `compare != nil` with a `subset`: no state beside it. It ends in one place
  (`endCompareOfSelected`), at the first photo that comes on screen and is not one of them, or when fewer than two are left;
  a batch from the grid that took them says it again in its last toast, if that comes within 2.5 s (`comparisonOver`). The
  grid in front keeps its own steps, through all.
  A step's key costs what it does among neighbours, whatever lies between (main-thread instructions, release, headless): 0.58
  and 0.56 M with 2 panes, 0.64 and 0.64 M with 4 for 40 selected of 5,000; 0.58 and 0.55 M, 0.66 and 0.63 M for 50,000 of
  100,000. At 1 and at 3 steps a second over 40 photos 199 files apart, each that came into view was sharp at once, 24 MP
  JPEGs and RAWs, but for one RAW of 296 (48 ms later). A grid open beside the viewer scrolls to each once it is sharp, in
  turns of about 1 ms.
- HUD: the info line and full mode's details are drawn in the Metal frame (`Renderer.overlay`, #147), so they change
  in the image's frame and a step commits no Core Animation layer (a `CATextLayer`'s new text cost 0.7–0.9 ms to commit
  on an efficiency core). Each box is drawn on a queue of its own as a text layer drew it (CoreText into a bitmap: its
  coverage in an R8 texture, or with colour glyphs such as an emoji the text itself, RGBA in Display P3) and
  composited over a black box of 0.55 opacity with rounded corners (a signed distance), pixel for pixel as Core
  Animation did but at the corners (`HUDOverlayTests`). The lines of the neighbours the renderer prepares (±1, +2) are
  drawn ahead, each as a step will show it (its best tier at the scale it opens with, its tags read ahead; while the
  filter no longer keeps the photo on screen, as they read once a step has taken it out), for those pixels and for
  what every line shows (`HUDState`): a step swaps its line in, a lookup. The HUD keeps the last 16 boxes, and the
  neighbours' on top of them. A line not drawn ahead (a jump, a mark, a zoom %) keeps the one shown until its box
  lands, then gets a frame of its own unless another frame shows it first; a step whose turn changed the set (the
  photo on screen moved or trashed) shows the target's line drawn before meanwhile. The badge, toasts, the message,
  the progress line and help are `CATextLayer`s above the Metal layer (no blur views), updated only on state changes.
  A badge (a state that holds, such as auto-advance) has a box of its own at the other end of the info line's row,
  measured only when its text is new to it: a second box keeps the text before, so a badge that turns at every step of
  an A/B comparison (`Auto-advance →` / `←`) swaps two boxes instead of measuring and drawing its text (93 against
  129 µs per HUD update with its commit). A symbol the line's font lacks (✕ falls back to Zapf Dingbats, ⚑ to Menlo)
  makes Core Text lay out a second font run (measured as 0.08 against 0.18 ms per update when the line was a text
  layer; drawn off the main thread now): rejects show ✗, a glyph of the font (picks still show the fallback ⚑). The
  window's title follows the photo once browsing pauses for 1.5 s, and at once when the Window menu opens: setting it
  cost a step 2 ms in a later turn.
  The size of its text, `[hud] font_size` (#128), is part of what a box is drawn for (`HUDStyle` in `HUDBoxKey` and
  `HUDState`), read when a box is laid out and never per frame: a change draws the line, the details and the neighbours'
  again, once each. Fonts, padding and corners are the design's at 12 points times size / 12. The badge is one line in
  half the row at most; a toast too long wraps; the badge, the details, a toast, the message and a pane's reason that
  would not fit their place are set smaller, by half points; so is the help, which lists every key. Wrapped text gets
  the breaks and the height of Core Text's lines: a text layer's are as tall as the fonts that draw them (Hangul, an
  emoji: taller than TextKit says), and left to itself it breaks some earlier; either cut the last line. The help's size
  is found from the widths of its lines, measured once, and only that size is laid out (one half a point smaller too
  where it just misses), a Core Text line per row: 2 ms of the main thread to open it at 1280×820, where a TextKit
  layout of all rows took 24. A resize that leaves its columns as they are moves the panel.
- VoiceOver (#128; `VoiceOver.swift`): the viewer view is an accessibility image whose label is the photo's name as the
  HUD shows it and whose value says its position, its place in a burst (if the bursts are made: asking makes none), its
  marks, that it is a RAW+JPEG pair and why it cannot be shown; with no photo it reads the message in the middle. The
  info line whole, full mode's details and auto-advance's badge are its More Content. In compare mode the view is a
  group with an image per pane, the selected one named so, and with the help open one of the help's lines. All of it is
  worked out when VoiceOver asks, nothing is kept up to date. What it would have to be told, it is: once stepping has
  paused for 0.25 s, one announcement of the last toast (a batch's progress left out) and of the photo on screen if it
  is another, so a skim says the photo it ends on alone. A toast that steps have left behind is said as an earlier
  photo's while it is on screen and not at all after that. What the photo's words lacked, because the folder was being
  listed or tags were being read, is said when it is there; after an undo of a mark, the photo's marks are. The object
  that does so exists only while `NSWorkspace.isVoiceOverEnabled` holds, observed from a second after launch: otherwise
  a step pays the check of a nil optional.
- Full screen: instant borderless (notch-aware) by default; native as an option.
- Updates (no Sparkle): `latest.json` of the latest GitHub release, read 11 s after launch (the updater is set up 1 s
  after launch, behind the first frame and its sharp tier), every 6 h and when the network returns (≥ 1 h apart), on a
  utility queue with an ephemeral `URLSession`. A newer zip is verified (SHA-256,
  code signature with Peekaboo's identifier and the running app's Developer ID team), staged on the app's volume
  (`~/Library/Caches/com.thilllon.Peekaboo/Updates`, or one fixed folder among the system's temporary items of the
  app's volume, so nothing piles up per run) and swapped in with one `renamex_np(RENAME_SWAP)` by the app's own
  executable (`--install-update`) once the app has quit and no other process runs the bundle: one scan of every
  account's processes (1.8–2.7 ms) before the signature check, and one more right before the swap, as the check takes
  14–53 ms and a copy started meanwhile would lose its bundle. With two accounts logged in, the other one's Peekaboo
  would go on from a bundle that is gone, reading the other build's files by path (#135). Another account's process is
  not waited for (its user comes from `proc_pidinfo`, 0.2–0.3 µs), this account's for up to 10 s at the first look (a
  second copy that quits). An install that fails there is recorded (`InstallFailure.plist` in the same cache folder):
  the next run says so in one toast (a file read on the utility queue 1 s after launch), and automatic checks then
  offer that version as a download instead of fetching it again to fail on every quit; "Check for Updates…" or a newer
  release tries again. Not after a bundle in use: nothing was swapped, the staged copy stays, and that version installs
  at a later quit, as the other Peekaboo may have quit by then (a disk image's copy is staged again too). That record
  stays, told, until the install, a manual check or a newer release: while the other account keeps its Peekaboo open
  (it stays open after its last window closes), the user hears of it once per version, not at every launch; a restart
  the user asked for ("Restart to Update", Replace and Restart) says why every time.
  Nothing of it runs before the first frame; launch → first frame is unchanged. The banner (an AppKit text field and
  buttons: 5–20 ms of main-thread work to build) waits for 1.5 s without input unless the user asked for it, so it
  never lands between two images or in a gesture.
- Folder access: macOS asks once for each of Desktop, Documents and Downloads, the first time the app reads it (a
  prompt that blocks the reading thread until it is answered). At first launch (`PeekabooFolderAccessRequested` in
  the app's defaults) `FolderAccessRequest` lists the three one after another on a utility queue, a second after
  launch next to the updater, so the prompts come right after installation instead of in the middle of browsing:
  nothing runs before the first frame, and the main thread spends one `UserDefaults` read on it (plus a queue hop at
  first launch). Only when LaunchServices started the app (launchd is its parent: Finder, the Dock, `open`, the
  updater's relaunch), because macOS charges what a process started from a shell reads to the terminal; never
  headless, in the self-test, with `PEEKABOO_ACTIONS` or outside an app bundle. A listing that is refused shows the
  opened image on its own with a 6 s toast that says how to allow it, again at either end of the set instead of
  "First image" / "Last image" (an opened folder says it as its message). EPERM (privacy protection) names the Files &
  Folders switch of the place the folder is in (Desktop, Documents or Downloads Folder; Removable or Network Volumes,
  from one `statfs` off the main thread), else Full Disk Access, the only setting for Mail, Messages or Time Machine
  backups; EACCES (the folder's own permissions) points to Finder › Get Info › Sharing & Permissions. While the
  folder is refused, the window becoming key lists it again (back from System Settings), off the main thread.
- One Peekaboo.app (`AppInstall`, `Installation`): a copy that runs from a disk image (a read-only volume under
  `/Volumes`) or from App Translocation's read-only path cannot update itself, and each downloaded version used to
  leave one more Peekaboo. main.swift decides first, on `argv[0]`: two C string comparisons, 0.1–0.4 µs on the first
  call (Foundation's `String.contains` on `Bundle.main.bundlePath` took 30–55 µs), plus one `statfs` for a path under
  `/Volumes` (2.5–6.5 µs, so a copy kept on a writable drive stays where it is). Such a copy skips the GPU, ImageIO and
  HEVC warm-ups and builds no window: it keeps the launch's files (command line, open-documents events) and, once
  launching has finished, asks before it installs anything (#139). A user-initiated queue reads what both Applications
  folders hold (`AppInstall.find`: one `Info.plist` per bundle, the very decision `install` makes, and two `access`
  calls for whether this user may replace the copy found), then the main thread shows one app-modal alert with the
  app's icon that names the versions (`InstallAlert`, built only then and run from the run loop, outside any Dispatch
  block, so the main queue keeps draining): nothing installed, “Install Peekaboo <v> in Applications?” (Install / Quit);
  an older build, “Peekaboo <old> is installed in Applications. Replace it with <new>?” (Replace / Quit); the same
  build, “Peekaboo <v> is already in Applications.” (Open / Reinstall, which replaces that copy where it is, quitting it
  first if it runs; Open / Quit for a copy this user may not replace, such as another account's in /Applications, where
  a reinstall would fail); a newer build, “A newer Peekaboo (<newer>) is already in Applications.” (Open It / Quit). The
  first button is the default, as the user has just opened this copy; Escape is Quit, never Reinstall. Quit installs and
  opens nothing and leaves the disk image as it is. An older build is never opened instead, as no installed copy keeps
  this one out: started with `--eject-disk-images`, 20261126-6c7b06 and 517cb0 eject the disk images of other accounts
  too (they predate #95); 517cb0 and later stage this copy from the image still mounted at their launch and install it
  (517cb0 at the next activation, without asking); and the updater installs the latest release when Peekaboo quits
  (`auto_install`, on by default). So only this build or a newer one ever gets `--eject-disk-images`. Another app
  at the target is not asked about (the copy launches here with a toast, as when an install fails). After the answer the
  flow is the one from before the question: a user-initiated queue installs the copy at `/Applications/Peekaboo.app`, or
  at `~/Applications/Peekaboo.app` when `/Applications` is not writable or the bundle there is not one the user may
  replace (another app of that name, another account's copy). An older or the same build there is replaced: copied into
  a new folder on the target's volume, its quarantine flag removed (Gatekeeper would ask again, or translocate
  it), verified like an update (identifier, version and build, the running app's signing requirement) and swapped in
  with one `renamex_np(RENAME_SWAP)`; 21–128 ms from a quarantined UDZO image for the 4.4 MB release bundle, 14–53 ms
  of it the signature check. The target is checked again right before the swap, and the bundle the swap moved out
  must be the one checked (not a newer build another installer put there meanwhile), or the swap is undone. A newer
  build in either Applications folder (or the same build in the other one) is kept and gets the files; another app of
  that name is never touched. Peekaboo stays open after its last window closes, so an older copy usually runs at the
  target: it is quit (`NSRunningApplication.terminate`), and the install waits until no process runs that bundle
  (`proc_pidpath` of every process, 1.8–2.7 ms a scan, so the update installer the quitting copy may start counts too)
  for at most 10 s, then reads the target again; a copy that does not quit leaves Peekaboo here with a toast. That
  scan names other accounts' processes too, which this session can neither quit nor hand files to (#135): an older
  copy that another account runs (its user from `proc_pidinfo`, 0.2–0.3 µs a process) fails the install at once, with a
  toast that says so, and nothing is quit. A copy of the same or a newer build that runs in this session
  (`NSRunningApplication`, matched by bundle URL) gets the files as they are; one that only another account runs
  counts as one that does not run. Otherwise the copy opens the files in the
  installed one, a new instance (`NSWorkspace.OpenConfiguration.createsNewApplicationInstance`) started with
  `--eject-disk-images=<pid>` (it never installs again; `--kept-newer` when nothing was installed), sends the files
  opened meanwhile after them, and quits. A second after launch, on a utility queue, the installed copy waits for that
  process to exit, quits the older Peekaboo copies that run from a disk image, and ejects every read-only local volume
  under `/Volumes` that this user mounted, is a disk image (DiskArbitration's device model, 0.24–0.41 ms, asked before
  anything on the volume is read: never an NTFS drive or a locked card, whose first read may have macOS ask for the
  Removable Volumes permission) with a Peekaboo.app of this identifier at its top, and holds no file it shows
  (`NSWorkspace.unmountAndEjectDevice`: 86 ms; an image still in use fails after ~1 s with `fBsyErr` and is tried
  once more 2 s later). Who mounted a volume comes with the list: one copy of the mount table (`getmntinfo_r_np`,
  waiting for no file system: 2.1–2.3 µs, where `FileManager.mountedVolumeURLs` took 6.3–7.6 µs and 2.5–19 ms on its
  first call) gives each volume's flags and `f_owner`, the uid that mounted it (0 for the system's; `st_uid` on a disk
  image, mounted with `MNT_IGNORE_OWNERSHIP`, shows whoever looks). Another account's images are neither asked about
  nor read, and the copies quit are this session's (`NSRunningApplication`): with two accounts logged in at once, the
  copy installed in one had ejected an image the other opened and tried to unmount the one the other's Peekaboo ran
  from (#90). One toast says which version is installed where and names the images left. If the install
  or the start fails, the copy launches as usual, with a toast that gives the reason on its own line. Tests
  (headless), `--selftest` and `PEEKABOO_ACTIONS` never install or eject, and tests answer the question through
  `Installation.Hooks.ask` (no alert is shown); `InstallAlertTests` lays out every alert of both questions without
  running it and checks its buttons, their key equivalents, the window's default button and the answer each response
  gives. The disk image `mise run dmg` builds holds Peekaboo.app alone, at the
  top of the volume where every released version looks for it: no Applications link, onto which a drag copied the app
  over the installed one behind Peekaboo's back.
- A newer Peekaboo opened while one runs (`DiskImageUpdate`): the downloaded copy is quarantined and was never opened,
  so Finder hands its launch to Gatekeeper's first-launch path (CoreServicesUIAgent), which brings the running copy to
  the front (`SETFRONT`) instead of starting the new one: the copy above never runs. So the running copy acts. A second
  after launch, next to the updater, it is created (0.15–0.25 ms of main-thread time once, about what the updater's own
  setup costs right before it; 11–17 µs warm); its two workspace observers are registered on its utility queue, because
  on the main thread they cost 0.9–1.8 ms (0.21–0.32 ms CPU, the rest waiting on the system). On every mount, and once
  for the volumes mounted already 2 s later, the queue looks at this user's disk images under `/Volumes` not seen yet
  (read-only local volumes whose device DiskArbitration calls a disk image, then one `Info.plist` each: a locked card, a
  read-only drive or a network share is never read, so macOS never asks for the Removable or Network Volumes permission
  on Peekaboo's behalf) and stages the newest Peekaboo.app of this identifier above the running build that runs on this
  macOS (`LSMinimumSystemVersion`: installed, a release for a newer one would not start, and the app it replaced would
  be gone) like a download: `<staging root>/<version token>/Peekaboo.app`, the updater's folder, copied, verified
  against the running app's Developer ID requirement, and only then cleared of its quarantine flag (`AppInstall.stage`:
  21.5–22.1 ms median for the 4.6 MB 20261126-6c7b06 bundle from the SSD, 2.6–3.1 ms of it the copy, the rest the
  signature check; a copy staged there before that still verifies is kept, 16–19 ms). A Peekaboo.app that is a symbolic
  link is never staged: staging would clear the quarantine flags of whatever it points to, and the install would put the
  link in the app's place (`UpdateInstaller.verify` refuses a link for every update, the helper's included). An ad-hoc
  signed app stages nothing: its requirement names no team, and a disk image comes without the manifest's SHA-256. A
  version whose install failed at this bundle (`InstallFailure.plist`) is not staged again, so a failing install cannot
  relaunch the app over and over, unless that install found the bundle in use (#135): it swapped nothing, and the other
  Peekaboo may have quit since, so that version is staged again; the first scan deletes the staged copies that are not
  above the running build. The
  staged copy stays when the volume is unmounted, the updater's clean-ups leave it (`keepStaged`), and a newer one
  replaces it. An activation costs one stored flag when nothing is staged (0.9 ns in a release build,
  `applicationDidBecomeActive` 1.0 ns with or without the component; a `Copy?` holds a URL, whose layout Foundation only
  knows at run time, and testing it for nil took 42 ns; the stack space `asyncAfter` needs, set up before the check,
  cost 7 ns until that part moved out of line). With a copy staged, `applicationDidBecomeActive` or
  `applicationShouldHandleReopen` (a plain click back into the window too) asks 0.25 s later, never sooner (not even
  when a copy is staged within that time), so that a photo opened from Finder with the activation is the one reopened.
  The staged copy and the bundle in its place are read again (76–88 µs, 0.14–0.22 ms the first time), then one alert
  asks, like the installing copy's (#139): “Peekaboo <new> is on the disk image. Replace <old> with it now?”, “Peekaboo
  restarts on this photo. Later installs it when you quit.” (Replace and Restart / Later). No button is the default
  (the alert's window then has no default button cell): the question also comes at a plain click back into the window,
  where a Return typed for the viewer (full screen) would answer it unread; Escape is Later. Later keeps the copy
  pending for the quit and leaves it out of the stored flag, so an activation costs that one check again, and only a
  newer copy staged later is asked about; an activation while the question is up asks nothing more, a copy staged
  meanwhile supersedes the one asked about (Replace and Restart asks about it then), and an answer that comes after the
  quit started does nothing. Replace and Restart reads both again, then the update installer is started with
  `--relaunch`, the photo shown and `--eject-disk-images`, and the app quits; the installer swaps the copy in and
  relaunches the app with `open -a <app> [photo] --args --eject-disk-images=<installer pid>` (the eject option only
  after a successful install; the photo only while it exists, since `open` refuses a missing file without starting the
  app, and a failed `open` is tried once more without it), so the relaunched copy ejects the Peekaboo disk images and
  says which version is installed where. The updater's ready download installs instead when it is as new or newer and
  the updater installs it on quit anyway (auto-install, or asked for; `restartToUpdate`, ejecting too): both answers
  then install it, and the question names it (“Peekaboo <ready> is ready to install (the disk image holds <new>).” when
  it is newer). There is never a second installer, and quitting with a copy staged installs it without a relaunch
  (asked about or not) unless the updater installs a build as new or newer then. The question waits
  for a mount still being looked at (counted on the main thread as AppKit posts it, so the activation the double-click
  on its copy causes is never lost to a slow scan), a copy being staged, a background file operation (copy, move to
  another volume, slow undo or redo, copying the picks, every reject trashed or moved; 2.5 s more so its result can be
  read) and a menu or modal panel
  (it runs in the default run-loop mode only), and needs the app still in front; one attempt per version and run, and an
  installer that cannot start leaves the app running with a toast. Never in tests (headless; they answer
  `DiskImageUpdate.Hooks.ask`), `--selftest`, `PEEKABOO_ACTIONS`, an installing copy, an app that cannot replace itself,
  or once the app quits. Releases up to 20261126-6c7b06 cannot do this: quit them before opening a newer one.
- Commands of other apps (#134): `run action "<id>"` and `list photos`, two Apple event commands for Shortcuts,
  AppleScript and the launcher's `--run` and `--list` (`Resources/Peekaboo.sdef`, `Commands.swift`). Not App Intents:
  linking the framework, weakly too, costs every launch 0.3–0.8 ms before `main`, and an extension is a second,
  sandboxed program that would still need these commands to reach the app. Cocoa Scripting makes the classes the
  dictionary names when an event arrives: a launch reads two more Info.plist keys, no more. macOS asks the user about
  each app that sends one. A command runs the action through `perform`, as a key does, only where the menu's rules
  allow it; an id or a filter longer than 4,096 bytes is refused unread. Never `exec:`, nor a folder or an app that the
  config does not name: Peekaboo may read folders the other app may not, and would put their photos where it can, or
  hand them to it. The names under `[slots]` and `[apps]` and `ask` are the user's choice. A slot with a relative path is
  not, nor is `last`: both can be a folder of the other app's own, next to a photo it opened there or through a link.
  `refusal(of:)` is the one check: whether the name is one of these, never whether it looks like a path or such an app
  is installed, in the turn the command runs in, so that the action looks it up in the same config. Nor a print: every
  question a command raises has no key (`FileActions.question`), and macOS's print panel prints with Return. No wall: the
  clipboard (`file.copy_image`) and the files of a list, each with a read-write sandbox extension from macOS, still bring an app
  the user allowed the photos themselves, as docs/CONFIG.md says. One rule says when a command runs (`missing(for:)`):
  once nothing it needs is missing, looked at every 20 ms by a timer that runs only then. It needs the folder listed,
  no rescan, zoom or burst step to come, the photo on screen shown, and the tags and subfolders unless the action is
  about that photo's file alone. What the keys do with half the metadata sweep, and say `so far` or put right as it
  goes on, needs the whole sweep: a rating filter with `[rating] xmp`, a list or a batch rename in capture-time order, a
  burst step. A list also needs the rescan that a batch holds until it has moved its photos. What goes by the names of
  files (`goesByNames`) waits where a key is refused (#125, `oldNames`): for a rename to end and be listed, and for the
  undos that wait. What takes photos (`takesPhotos`: `file.…`, `meta.…`, a batch) also waits while one that came back, or was
  passed over and has ended, awaits its folder's listing (`outdatedPhotos`, #229), whichever photo it is about; a key is
  refused for that one alone. An undo or redo waits for a rename, or for the photo it would bring back (#229), in the line of
  the keys (`waitingUndos`), so that what the user does next drops it, and says so. After a minute the command is refused
  with what is missing and nothing runs, so none is ever about a photo or a set that is not known; the app's own
  actions (`app.config`), which are about neither, wait for an open menu only. Commands keep their order. One means
  what was open when it came (`openGeneration`) and, if it is about the photo on screen, the one there when its turn
  came and the folder was listed (`seePhoto`: until then an open keeps the photo of the folder before, or the RAW of a
  pair), which it follows through renames (`takeRenames`), so that it never takes another photo that got its name: when
  the user has gone on by the time it could run, it is an error and nothing is done. While Peekaboo asks
  something (an alert, a sheet, the open panel) they are refused, since a modal loop still delivers events, and they
  are held while a menu is open, whose Move to Trash is about the photo it was opened on. A question that a command
  raises comes unasked, so neither the button of an alert or of the rename sheet (`FileActions.question`) nor a folder in
  the picker (`askDestination`) has a key. The answer is the toast, or an error with its text: a result says how it ended
  (`FileActionResult.ending`), a refusal goes through `refuse`, and what the action leaves to end later is its `Work`,
  so another copy's failure or the user's next toast is never its answer: background work, the open panel, and a zoom, a
  burst step, an undo or a rename's sheet that waits (`Pending`, which tells its command when another action drops it).
  The same ending says whether the undos that wait go too: not when half of a change was done (`incomplete`), which is an
  error for a script all the same. When a copy, a move, the Trash or a rename fails, the one that was for it goes, and those
  behind it (`endsUndos`). The files of a list are sent off the main thread (5,000 cost macOS 0.2 s, a sandbox extension each).
  Past 25 MB macOS drops the reply and the script gets a bare -1741, so a list that may come near is refused with the
  number that fits (`ViewerCommand.tooMany`);
  a set with a folder that did not list or a tree past its bounds is refused too, never listed in part. Another open
  ends what the folder before was waiting for, its rescans
  included (`endTree`), so a share that sleeps or a tree still listing holds no command of the next one. A copy that
  asks where to copies the set it asked about, whatever is opened while the question is up (`copy(_:count:to:)`). A
  folder that comes without its slash is one, whatever its name (`Smith.RAW`): a single item costs one `fileExists` on
  the main thread, a few microseconds for a file AppKit has looked at there already, unpacking the event; of several,
  the listing tells. A path that is not there opens as a folder unless its name is a photo's: as a file either would
  have its parent folder browsed, whose picks a batch then took. `asFolder` alone decides that, by the slash it puts:
  every listing (a tree's, one folder's, a set's) goes by it where nothing is. Every open is one, the same again at
  once too, since the command between may have changed what shows; only the files of the launch's arguments, which
  AppKit may deliver as an event before the launch has ended, are not opened twice.

### Animation

GIF, APNG, animated WebP, HEICS and AVIS (`ImageInfo.isAnimated`: more than one frame in one of those types; HEIC
collections such as dynamic wallpapers, TIFF pages and ICO sizes stay stills). The pipeline decodes frame 0 like any
still, so an animation shows as fast as a photo and its neighbours are prefetched as usual; once it is on screen (and
the user is not skimming past it), an `AnimationPlayer` takes over. Stills never create one. Frames are exact tiers:
an early rendition (`isApproximate`) on screen holds autoplay back until its exact tier shows, a frame shown clears it,
and an early rendition never replaces a frame.

- **Frames**: ImageIO composites them (disposal none / background / previous, blending source / over), checked against
  hand-made GIF, APNG and WebP files; animated WebP through libwebp instead (below). One quirk: ImageIO declares some composited GIF frames opaque although an earlier
  "restore to background" left them transparent; their fourth byte is the canvas alpha and is honoured.
- **Timing**: per-frame unclamped delays (APNG needs the frame's own properties; its container holds ImageIO's clamp at
  50 ms), browser clamping (≤ 10 ms plays as 100 ms), ImageIO's loop counts (plays; 0 = forever; a GIF without the
  NETSCAPE extension plays once), the last frame stays after the last play.
- **Decoding**: one serial queue, in order, into a page-granular pool of the player's own. When all frames fit
  `min(screen budget / 8, 256 MB)` each is decoded once and kept (later loops decode nothing); otherwise a window of up to
  8 frames ahead. Corpus: 400×400 GIF 0.8 ms / WebP 0.5 ms per frame, 44 frames = 27.5 MB kept. Frames are canvas-sized,
  so an animation one frame of which does not fit that budget stays a still (`AnimationPlayer.fits`: an 11 KB WebP
  declaring a 12000×12000 canvas kept 1.1 GB of frames, a 2.3 GB footprint, 0.5 s per frame).
- **Animated WebP through libwebp**: ImageIO re-composites a WebP from its first frame for every frame it returns (with
  any caching option, and in its own `CGAnimateImageAtURLWithBlock` too), so frame *i* cost O(*i*): the corpus WebP
  grew from 3 to 31 ms per frame over its 44 frames, a 1920×1080 × 50-frame one from 34 to 309 ms and played 41 of 100
  frames late. `WebPFrames` decodes with libwebp's `WebPAnimDecoder` (libwebp 1.6.0, built by `mise run deps`), which
  keeps the canvas and adds only the next frame; ImageIO still reads the timing. `peekaboo-bench anim`, M4 Pro, ImageIO
  → libwebp: 400×400 × 44 p50 11.0 → 0.53 ms, p95 21.9 → 0.80 ms per frame; 1920×1080 × 50 p50 157 → 6.4 ms, p95 298 →
  11.9 ms, late frames 41 → 0 of 100, on-screen duration error +63 → 0 ms. The frames match ImageIO's within codec
  rounding (max 8 levels, mean < 0.5; `AnimationTests`). A file libwebp reads differently (frame count, canvas) stays
  with ImageIO. GIF and APNG keep the previous canvas (flat ~1 ms per 480×270 frame over 600 frames), but a backward
  step outside the kept frames re-composites from the start (600 frames: 0.46 s); so does a WebP's.
- **Pacing**: the view's display link, running only around frame deadlines (paused between them, woken by a timer 1.5
  refreshes early). A frame due within half a refresh is shown at that refresh; the timeline does not drift and is
  re-anchored when a frame is more than one frame late (no catch-up burst). Headless at 120 Hz over 3 loops of the corpus
  GIF / WebP (90 ms frames): on-screen duration − declared mean +0.03 ms, |error| p95 6.7 ms (the 8.3 ms refresh grid),
  no late frames. Playback pauses while the window is hidden, occluded or minimised and stops on navigation.
- **Rendering**: frames bypass the prepared-neighbour cache. While playing no pyramid is built: views that would read one
  (frame shown below half size) draw bilinear from level 0, all others take their usual path (level-0 HQ canvas, 1:1,
  sharp bilinear). GPU per frame at 3456×2234 / 1440×900 (M4 Pro): pyramid of a 3840×2160 frame 4.1 ms (9 ms wall),
  level-0 canvas 0.4–1.6 ms, bilinear 0.1–0.7 ms. Paused, stepped or finished: the full PPR path, pyramid included.
- **Keys**: `view.play_pause` (`k`), `view.frame_prev` / `view.frame_next` (`,` / `.`, pause and step, repeat while
  held); the full HUD shows `Frame i/N`.

## 6. Performance budget

| Path | Target |
|---|---|
| Prefetch hit: key → frame submitted (CPU encode + GPU) | ≤ 1 ms (measured encode 0.05–0.09 ms, GPU 0.3–0.5 ms) |
| Prefetch hit: key → on glass | ≤ 1 refresh: present → glass 5.9 ms median with display sync off (13.6 ms with it on) |
| Miss, embedded preview available: first pixel | ≤ 12 ms after the key |
| Cold launch (Finder) → first pixel | ≤ 250 ms (measured skeleton-equivalent 258 ms; remove the ~70 ms main-thread stall before the first present) |
| Resident re-open → first pixel | ≤ 80 ms |
| GPU per frame at 3456×2234 | ≤ 3.5 ms |
| Main-thread work per navigation | ≤ 1 ms |

Measure with `PEEKABOO_TRACE=1` (stderr timeline) and `peekaboo-bench`.
