<p align="center">
  <img src="docs/assets/icon.png" alt="Peekaboo" width="128" height="128" />
</p>

<h1 align="center">Peekaboo</h1>

<p align="center">
  <strong>An ultra-fast, keyboard-first image viewer for macOS on Apple Silicon.</strong><br />
  The next photo is already decoded before you press the key. Sharp pixels in a frame, not a spinner.
</p>

<p align="center">
  <a href="https://github.com/thilllon/peekaboo/releases/latest"><b>Download Peekaboo</b></a> ·
  <a href="https://thilllon.github.io/projects/peekaboo/">Website</a> ·
  <a href="docs/CONFIG.md">Configuration</a> ·
  <a href="docs/DESIGN.md">Design</a>
</p>

<p align="center">
  <a href="https://github.com/thilllon/peekaboo/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/thilllon/peekaboo/ci.yml?branch=main&logo=githubactions&logoColor=white&label=CI" alt="CI" /></a>
  <a href="https://github.com/thilllon/peekaboo/releases/latest"><img src="https://img.shields.io/github/v/release/thilllon/peekaboo?label=release" alt="release" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20%C2%B7%20Apple%20Silicon-black?logo=apple" alt="macOS 14+" />
  <a href="./LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT" /></a>
</p>

<p align="center">
  <img src="docs/assets/screenshot.jpg" alt="Peekaboo showing a photo with its minimal HUD" width="100%" />
</p>

## Why it is fast

Everything below was measured on a MacBook Pro M4 Pro (see [docs/research.md](docs/research.md)).

- **Hardware decoding, zero copies.** Baseline JPEGs go through the Apple Silicon JPEG engines (24 MP in 50 ms vs 109 ms for
  libjpeg-turbo), HEIC and AVIF through the hardware decoders with their YCbCr converted on the GPU (a 12 MP HEIC in 12 ms,
  10-bit ones 20× faster than before), and the decoded pixels are handed to the GPU without a single copy.
- **No slow format left behind.** PNGs go through Peekaboo's own decoder (inflate on one core, unfilter on another),
  about twice as fast as ImageIO with identical pixels: 24 MP in ~145 ms instead of ~300. Progressive JPEGs, which no
  hardware decodes, show their first-pass scans while the exact decode finishes on another core: a 101 MP photo looks
  sharp (52 dB) after 94 ms instead of 680 ms.
- **The next image is already there.** A predictive prefetcher schedules every decode by *when you will reach that image*,
  scales its look-ahead with how fast you browse, and switches to embedded previews while you hold an arrow key.
  On a 120-photo folder it hits 100 % of steps when browsing steadily and 96 % while holding an arrow key
  (XnView MP reads one image ahead). A prefetched image is a 0.3 ms GPU present, on glass ~6 ms later.
- **Low quality first, then exact.** Each image arrives in tiers — embedded preview, screen-size decode, full resolution — all
  drawn in one coordinate system, so a sharper tier never shifts the picture. Camera previews come straight out of the file:
  2–3 ms for JPEGs with an MPF preview, 10–34 ms for RAW (ARW, CR3, NEF, RAF, DNG). At 100 %, a RAW that carries a
  full-size JPEG (Nikon NEF, Canon CR3, ProRAW DNG) shows that instead of its RAW decode: a 46 MP NEF in 0.13 s
  instead of 0.58 s.
- **A custom renderer (PPR).** A linear-light Lanczos-3 pyramid plus a residual resample keeps zoomed-out images as sharp as an
  offline Lanczos resize (48–74 dB PSNR) at a constant ≤ 3 ms per frame, at any zoom. While you pinch it draws a cheap
  trilinear frame and re-rasterises 90 ms after you stop.
- **Native and resident.** AppKit + Metal, no Electron, no SwiftUI; the first frame is committed ~80 ms after the process
  starts. Closing the window keeps the app warm, so the next open takes ~65 ms.

## Features

- Opens one file and browses its whole folder in Finder order (or by date, size or capture time, either way:
  `[general] sort`; by capture time two photographers' cards copied into one folder play as one shoot once the background metadata
  read has them (cards in subfolders of their own too, with `merge_folders`), and ⇧O lines up a camera whose clock was off; `wrap` goes from the last photo to the first), or a folder with
  every photo of its subfolders (camera cards, parts of the day), its own first: the first photo shows as soon as its
  folder is listed, and ⌥↓ / ⌥↑ go to the next and previous folder; JPEG, HEIC / HEIF (10-bit and HDR PQ / HLG camera files,
  grids, sequences, depth and Live Photo stills, `.hif`), AVIF, PNG, WebP, TIFF, GIF, JPEG XL, PSD, EXR and camera RAW
  (embedded previews first; at 100 % the camera's full-size JPEG when the file has one, with `JPEG` or `RAW` in the HUD
  and `j` for the RAW decode, as camera sharpening can flatter focus).
- Plays animated GIF, APNG, animated WebP and HEIC / AVIF sequences with their frame timing and loop counts: `k` pauses,
  `,` and `.` step a frame. Stills pay nothing for it.
- Keyboard-first and fully remappable: record new keys in Settings (⌘,) — a key that is taken names its action, and
  pressing it again moves it — or edit the TOML file, which reloads as you save it. Shortcuts keep working with
  non-Latin input methods (Korean, Japanese, …).
- Culling keys borrowed from Lightroom: 0–5 stars, 6–9 colour labels, P / X / U flags, Shift to act and advance (`a`
  turns auto-advance on for plain keys) — stored as Finder tags; optionally (`[rating] xmp`) the camera's and XMP
  sidecar ratings count too, and a RAW's rating, label and flag also go to its `.xmp` sidecar for Lightroom. Marking or removing a photo goes on in the direction you
  browse. A cull counter in the HUD (`★3+ 112 · ✗ 4210 · Picks 37/40`, against a target you set), a picks-only view
  (`v`), a filter by flag, rating and colour label (View › Filter; `shift+v` shows the photos with the label of the one
  on screen), bursts by gaps in capture time (⌥→ / ⌥← between them, ⇧B to browse within one), one key to copy every
  pick to a folder (`shift+c`, never overwriting) and one to move every reject to the Trash (⇧⌘⌫, after a confirmation;
  or to a slot such as `./_rejects`, File › Move All Rejects to…), each undone in one step, and a batch runner that runs a
  move, a copy, the Trash, an app or a shell command (`exec:…`), makes a smaller JPEG or HEIC of each (⇧⌘E; ⌘E of the
  photo on screen), or sets a rating, a label or a flag, on
  every pick or every photo of a filter in the background (Esc stops it), and renaming the photo (F2) or
  every pick (⇧F2) with a template of EXIF placeholders (`{date}_{camera}_{index:3}`, its RAW and sidecars along, never
  over another file, one undo), take a 5,000-photo shoot down to its keepers, over as many sittings as it takes: a folder opens again at the
  photo you left it on, and File › Open Recent (and the Dock menu) lists the folders and files you opened. Then show the
  picks to the client: a slideshow (⇧⌘F) plays what is browsed, every few seconds, looping or shuffled, each next photo
  decoded ahead; or print them, or save them as a PDF (⇧⌘P; ⌘P the photo on screen): contact sheets of up to 12 by
  12 with file names, or one a page, in the background while you go on browsing.
- An image list at the right edge (`t`): the thumbnail and name of every image, picks flagged, the image on screen
  selected; a click shows another. With it open, a change of image only moves the highlight, and a step past the rows
  in view moves them by one row, which was drawn ahead (after a jump past the rows in view, the list follows once the
  image is sharp); thumbnails come from what the viewer already decoded or the files' embedded previews, in the
  background, for the rows on screen and, once the image on screen is next to their edge, the row on each side, and a
  file is decoded for one only when the viewer has nothing else to decode.
- A thumbnail grid in a window of its own (`⇧T`): every photo browsed in rows, with its name, marks, number in its burst and a
  RAW badge, the photo on screen with a border. It is the same place in the same set as the viewer: arrows, marks, filters,
  moves and the Trash work on the photo with the border, a double click or anything about the picture (100 %, full screen,
  compare) brings the viewer forward. `=`, `-` or a pinch makes the photos small to find a scene or large to compare
  expressions, and ⌘0 shows the 40 that are left all at once. Click, ⌘-click, ⇧-click, ⇧ with an arrow, ⌘A or draw a rectangle to select photos: one key then
  rates, rejects, moves, copies, exports, prints or trashes them all, one ⌘Z takes it back, ⇧S or ⇧D compares them side by
  side and steps through them alone, and ⌥⌘A brings back the selections let go by mistake, one after the other. The rows are
  painted on other threads before they scroll into view, 100,000 photos scroll like 100, and closed it costs nothing.
- Import from cards (⇧⌘I): copies what is new on every card that is in, all at once, into a folder by day, by card or with a name
  of yours, and to a second disk in the same go; it never overwrites, renames or deletes anything. What you trashed since does
  not come back from a card that was not emptied, unless you ask for it. Every file is read once from
  the card, read back from each disk and compared before it gets its name, and what could not be copied is listed by name. Look
  through the first photos and mark them while the rest is copied, and eject each card from its row once all of it is checked. If
  you like, the window opens when a card is put in.
- A metadata window (⌘I): every EXIF, IPTC and XMP field of the photo on screen (a RAW's XMP sidecar too) and a map for
  its GPS position, in sections that stay collapsed as you left them; it follows the photo once you stop browsing, read
  in the background.
- Rotations and flips saved into the JPEG (⌘S) without recompressing it: only the orientation in its header changes, in
  place where the photo has one, so its Finder tags stay. ⌘Z takes it back, byte for byte.
- Trash with undo, move/copy to configurable slots, reveal, copy path or image, open with your editor, shell templates.
- Instant (non-animated) full screen that respects the notch; HDR/EDR photos on XDR displays, all of them or the one on
  screen (⌥D).
- Pinch/scroll zoom around the pointer, pixel-exact 100 %, and a pixel grid when you zoom in to 800 % or more (`'`
  turns it off and on); never at fit or fill, so an icon enlarged that far to fit the window opens without it.
- A choice of resampling kernel for the sharp re-render (Lanczos-3, crisp or soft), with sharpness and anti-ringing.
- VoiceOver reads the photo on screen (its name, position, stars, flag and label), each photo of the side-by-side view and
  of the thumbnail grid, and the help, and says the next photo once you stop on it; the size of the overlay's text is a setting.
- Face zoom for checking focus on the eyes: ⇧F shows the photo's first face at 100 %, ⇧F again the next one. Faces are
  found in the background (Vision, on the pixels already decoded for the photo on screen and the two on each side,
  never while you skim); `[view] face_zoom = false` turns it off.
- AF point zoom: ⇧A shows the point the camera focused on at 100 %, from Canon, Sony and Nikon (Z 5, Z 6, Z 6II, Z 7,
  Z 7II, Z 50, Z fc, Z 30) maker notes (CR3, CR2, NEF, ARW and their JPEGs) or an iPhone's subject area. Read on the
  first ⇧A on a photo, never while you browse.
- Inspection overlays for checking exposure and focus, each on a key: a histogram, clipped highlights and shadows, focus
  peaking, and an exposure boost that brightens the view of a dark photo. All are computed on the GPU from the image on
  screen; the file never changes, and nothing of them runs while they are off.

## Install

1. Download `Peekaboo-<version>.dmg` from the [latest release](https://github.com/thilllon/peekaboo/releases/latest)
   (the volume is named after the version too, e.g. "Peekaboo 20261125-ab2342") and open Peekaboo on it. It asks
   first, then installs itself into Applications (`~/Applications` when you may not write to `/Applications`),
   replacing an older copy if you agree (an older Peekaboo that is still open is quit first; one open in another
   account is left as it is, and Peekaboo says so) but never a newer one, opens your files from there and ejects the
   Peekaboo disk images. There is always one Peekaboo; only its version changes. With an older Peekaboo open, opening
   the new one asks whether to replace it now (Peekaboo restarts on the photo shown) or when you quit.

   Or with Homebrew: `brew install --cask thilllon/tap/peekaboo`. Use the full name: homebrew/core has an unrelated
   `peekaboo` formula. With Peekaboo already installed from its disk image, add `--adopt`. The cask links the
   `peekaboo` command too, and the app then updates itself, so `brew upgrade` leaves it alone.
2. Releases are signed with a Developer ID and notarized by Apple, so Peekaboo opens like any other app, and they update
   themselves.
3. At first launch macOS asks, once for each, whether Peekaboo may access your Desktop, Documents and Downloads folders:
   Peekaboo lists the folder of the image you open so you can browse it, and asks then rather than in the middle of your
   work. macOS keeps the answers, across updates too; change them in **System Settings → Privacy & Security → Files &
   Folders**. In a folder Peekaboo may not read, the image you open shows on its own and a toast says how to allow it.
4. Optional: make it the default viewer with Finder → Get Info → Open with → Peekaboo → Change All.

Requires macOS 14 (Sonoma) or later on Apple Silicon.

**Versions** are the release commit's day and the start of its hash, e.g. `20261125-ab2342`. Peekaboo › About Peekaboo,
Settings and `peekaboo --version` show it with the build number, e.g. `20261125-ab2342 (35)`.

**Updates**: when it is online, Peekaboo looks for a newer release (10 s after launch at the earliest, then every 6 hours and
when the network comes back; never while it launches or on the main thread). A new release is downloaded in the background,
verified (SHA-256 and code signature) and installed when you quit, or at once with **Restart to Update** (while another
account has the same Peekaboo open, at a later quit). Peekaboo › Check for Updates… (or Check Now in Settings › Updates,
which shows the status) looks now. Turn either part off in Settings › Updates or under
[`[updates]`](docs/CONFIG.md#updates).

## Usage

Open an image from Finder (Open With → Peekaboo), drop files or folders on the window or Dock icon, or press ⌘O.
Opening one image browses its whole folder; a folder browses its own photos, then each subfolder's, depth first
(`[general] recursive = false` keeps to the folder itself); several folders browse one after another, as one set. A
RAW and a JPEG of the same name are one photo, shown as the JPEG (`j` shows the RAW's decode), and the Trash, moves and
copies take the RAW and its `.xmp` sidecar along (`[general] pair_raw_jpeg = false` keeps them apart). A
folder opened again starts at the photo you left it on (⌘↑ goes to the first; `[view] resume = false` turns it off);
File › Open Recent and the Dock menu list what you opened lately. A photo opens fitted to the window; with
`[view] fit = "shrink"` (Settings › Viewer › Fit) one smaller than the window opens at 100 % instead of enlarged.

| Keys | Action |
|---|---|
| → ↓ Space · ← ↑ ⌫ | next · previous |
| Home · End · `[` `]` | first · last · jump 10 |
| ⌥↓ · ⌥↑ | first photo of the next · previous folder |
| ⌥→ · ⌥← · ⇧B | first photo of the next · previous burst · keep next and previous within the burst |
| `z` / double-click · ⌘0 · ⌘1 · ⌘2 | fit ↔ 100 % · fit · 100 % · 200 % |
| `` ` `` / ⌘-click, held | 100 % around the pointer until you let go |
| `=` `-` · pinch · ⌘-scroll | zoom around the pointer |
| `'` | pixel grid from a zoom of 800 %, not at fit or fill (on by default) |
| ⇧F | 100 % on a face; again: the next face |
| ⇧A | 100 % on the camera's AF point |
| ⌥H · ⌥C · ⌥F · ⌥E | histogram · clipping · focus peaking · exposure boost (`[view] exposure_boost` stops), of the image on screen |
| ⌥D | the photo on screen in HDR (gain map, PQ / HLG), until you leave it; again: SDR |
| `f` / Return · Esc | instant full screen · leave |
| `i` · Tab · `b` · `?` | HUD (minimal → EXIF) · hide overlays · background · all shortcuts |
| `r` `shift+r` · `\|` `_` · ⌘S | rotate · flip · save that into the JPEG, without recompressing it |
| `k` · `,` `.` | play / pause an animation · previous / next frame |
| `0`–`5` · `6`–`9` · `p` `x` `u` (+Shift = and advance) | stars · colour labels · pick / reject / clear |
| `v` · ⇧C | picks only (and back) · copy every pick to a folder |
| ⇧⌘⌫ | every reject to the Trash (asks first; ⌘Z puts them all back) |
| `t` | image list at the right edge (a click shows that image) |
| ⇧T | thumbnail grid, and back to the viewer (arrows go by rows, a double click shows the photo, Esc closes it) |
| `=` `-` · ⌘0 | in the grid: larger · smaller photos · all of them in view |
| ⌘A · ⇧⌘A · ⌥⌘I · ⌥⌘A | in the grid: select all · none · the others · those selected before |
| ⇧S · ⇧D | compare 2 · 4 photos side by side, zoom and pan locked; marks apply to the selected pane (Esc: one photo). In the grid with photos selected: those alone |
| ⇧⌘F | slideshow of the photos browsed (picks, a filter, a burst), looping, shuffled if set; any key stops it |
| ⌘I | metadata window: every EXIF, IPTC and XMP field of the photo on screen, a map for GPS; collapsed sections remembered |
| ⌘⌫ · ⌘Z | move to Trash · undo |
| `m` · `c` · ⌥1–9 | move / copy to a slot |
| ⌘C · ⌥⌘C · ⇧⌘R · `e` | copy image · copy path · reveal in Finder · open in editor |
| ⌘E · ⇧⌘E | export the photo · every pick as a JPEG or HEIC: size, quality, metadata, folder and name in one sheet |
| ⌘P · ⇧⌘P | print the photo · every pick, on contact sheets or one a page, or save them as a PDF |
| ⇧⌘S · ⌥-drag · right-click | share sheet (File › Share All Picks… shares every pick) · drag the photo out into Finder or another app · file actions and marks. In the grid a plain drag takes out all the photos selected, and ⇧⌘S, ⌘C, ⌥⌘C, ⇧⌘R and a right-click on one of them are for them all |

Every binding is configurable, and swipes, clicks and mouse buttons can be bound like keys (`swipe_left`, `mouse4`;
none is by default); the full table is in [docs/CONFIG.md](docs/CONFIG.md#default-keymap).

Command line: `peekaboo <image-or-folder> …`, `peekaboo --run <action> …`, `peekaboo --list [<filter>]`, `peekaboo --version`, `peekaboo --help` (linked by the Homebrew cask, or installed into `~/.local/bin` by `mise run install`). Shortcuts and AppleScript run the same actions, with folders and apps by their names in config.toml: [docs/CONFIG.md](docs/CONFIG.md#shortcuts-applescript-and-the-command-line).

## Configuration

Press ⌘, for Settings: every option (viewer, keyboard shortcuts, move/copy slots, apps, ratings, memory, HDR decoding,
updates) and the default-viewer switch per image type. Settings writes `~/.config/peekaboo/config.toml`, changing only
the lines it must and keeping your comments; the file is the single source of truth, so edits in your editor apply
live and show in Settings too (Peekaboo › Open config.toml). The file lists every setting at its default and the
whole keymap, nothing hidden in the code; later versions append what they add. See [docs/CONFIG.md](docs/CONFIG.md)
for every option and action.

## Build from source

```sh
mise install              # pinned gitleaks, lefthook, cmake
mise run setup            # git hooks
mise run deps             # static libjpeg-turbo and libwebp (pinned, checksum-verified) for macOS 14 → .deps/
mise run install          # build the release app into /Applications (replacing the copy there)
```

`swift build`, `swift test`, `mise run app`, `mise run dmg`, `peekaboo-bench <anim|config|decode|faces|metadata|picks|pipeline|render|thumbs|tiles>`.
Releases: `mise run release` (see [AGENTS.md](AGENTS.md#releases)).

## How it works

| Module | Responsibility |
|---|---|
| `PeekabooCore` | decoding routes (ImageIO hardware paths, libjpeg-turbo lane, own PNG decoder, embedded previews), predictive prefetch scheduler, tiered cache, background metadata sweep (capture time, rating, subject area), animation player, folder model, config & keymap |
| `CPeekabooDecode` | C decoders where ImageIO is slow: PNG (system zlib, two-thread pipeline), early renditions of progressive JPEGs |
| `PeekabooRender` | Metal renderer: zero-copy textures, Lanczos-3 pyramid, residual resampler, colour management, settle-time refinement |
| `PeekabooApp` | AppKit shell: window, input, HUD, full screen, file actions |
| `PeekabooBench` | performance regression CLI |

The decisions and the measurements behind them are in [docs/DESIGN.md](docs/DESIGN.md) and [docs/research.md](docs/research.md).

## License

[MIT](LICENSE)

Peekaboo links [libjpeg-turbo](https://libjpeg-turbo.org) and [libwebp](https://chromium.googlesource.com/webm/libwebp)
statically. This software is based in part on the work of the Independent JPEG Group. libjpeg-turbo's license (IJG,
Modified BSD, zlib) ships in the app as `Contents/Resources/LICENSE-libjpeg-turbo.md`, libwebp's (BSD-3-Clause and its
patent grant) as `Contents/Resources/LICENSE-libwebp.txt`.
