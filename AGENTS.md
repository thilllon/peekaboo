# Peekaboo — instructions for coding agents

Peekaboo is an ultra-fast image viewer for macOS on Apple Silicon. **Speed is the product.**

## Rule #1 — performance is the first principle, always

**Performance comes first, no matter what, in every decision.** When anything conflicts with speed —
a feature, a setting, a dependency, UI polish, code style, a deadline — speed wins. Judge every change
first by launch-to-first-pixel, next/previous latency, time to sharp and zoom/pan smoothness
(120 Hz ProMotion, 144 Hz external), and only then by features.

- New features must cost ~0 on the hot paths: nothing on the launch path before the first frame,
  nothing on the main thread during navigation; initialise lazily, after the first frame, off the main thread.
- Measure before and after on the target Mac (`PEEKABOO_TRACE=1`, `peekaboo-bench`, `--selftest`) and put
  the numbers in the PR. A change without numbers that touches a hot path is not done.
- If a request would slow a hot path, find a design that doesn't, or say so plainly. Never ship a silent regression.

## Non-negotiable rules

- **Never commit secrets or personal data**: tokens, keys, certificates, `.env` files,
  personal e-mail addresses, absolute home paths (`/Users/<name>/…`), agent scratch paths.
  `gitleaks` (config: `.gitleaks.toml`) runs on every commit and push via lefthook and in CI.
  Never bypass it (`--no-verify`, `LEFTHOOK=0`); remove the offending content instead.
- **Env files**: real values only in untracked `.env.<name>` files (e.g. `.env.production`, mode 600);
  the committed `.env.example` lists the same keys with empty values. Signing private keys never go in
  any env file: they stay in the login keychain and the `AuthKey_*.p8` file (mode 600, outside the repo).
- Commit messages: imperative subject line. The lefthook hooks reject a commit whose author is not the GitHub noreply
  address or whose message carries AI attribution.
- Merge with `gh pr merge <N> --squash --delete-branch --author-email "$(git config user.email)"`. GitHub makes the squash
  commit itself, past the hooks, and without that option its author is whatever address the account uses. CI on `main`
  fails when it is not the noreply one.
- **No AI attribution anywhere**: no `Co-Authored-By` trailers, no "Generated with …" lines, no agent session
  URLs or IDs in commits, PR titles/descriptions, issues, comments or release notes.
- One GitHub issue per workstream; PR descriptions say `Closes #N`. Merge only when
  `swift build` and `swift test` pass (CI runs both plus the secret scan).
- Keep `main` lean: delete unused code, functions, files, scripts and prototypes instead of
  leaving them behind.

## Setup

```sh
mise install       # pinned gitleaks, lefthook, cmake (mise.toml)
mise run setup     # installs the git hooks
mise run deps      # static libjpeg-turbo and libwebp for the deployment target → .deps/ (linked into PeekabooCore)
```

## Commands

| Task | Command |
|---|---|
| Static C dependencies | `mise run deps`: pinned libjpeg-turbo and libwebp, SHA-256 checked, built for macOS 14 arm64 into `.deps/` (no-op when up to date) |
| Debug build | `swift build` (`mise run build`) |
| Unit tests | `swift test` (`mise run test`) |
| Release app bundle | `mise run app` → `build/Peekaboo.app` (version and build number of `HEAD`; `VERSION=` / `BUILD=` override) |
| Install locally | `mise run install` → `/Applications/Peekaboo.app`, replacing the Peekaboo there (`~/Applications`, as the app itself does, when `/Applications` is not writable or holds a Peekaboo.app the user may not replace; never a running copy: quit it first), + `peekaboo` CLI in `~/.local/bin`; removes the `~/Applications/Peekaboo.app` older builds of the task left. `DEST=` installs there and touches nothing else |
| DMG + updater zip | `mise run dmg` → `build/Peekaboo-<version>.dmg`, `build/Peekaboo-<version>.zip` |
| Release | `mise run release`: version of `HEAD`, notarized DMG, tag `v<version>`, GitHub Release (see [Releases](#releases)) |
| Secret scan (history + tree) | `mise run secrets` |
| Latency trace | `PEEKABOO_TRACE=1 build/Peekaboo.app/Contents/MacOS/Peekaboo <image>` |
| Benchmark corpus | `mise run corpus` → `~/Library/Caches/peekaboo-corpus` (override with `PEEKABOO_CORPUS`; its derived files need `brew install jpeg-turbo webp`) |
| Benchmarks | `swift run -c release peekaboo-bench <suite>` |

## Debug switches

| Switch | Effect |
|---|---|
| `PEEKABOO_TRACE=1` | timestamped stderr trace: decode paths and ms, scheduling, present mode, HUD, toasts, the metadata sweep's passes (also `[debug] trace`, from the config apply on) |
| `PEEKABOO_ACTIONS="nav.next,zoom.toggle,…"` | run action ids 1 s after launch, 400 ms apart (smoke runs, screenshots) |
| `Peekaboo --selftest <folder>` | open the folder, measure launch → first frame and action → frame latency, print one JSON line, exit |
| `Peekaboo --selftest <folder> --grid` | the same launch, then the thumbnail grid (#115) instead of the steps, in about a minute, under `grid`: opening and the first page (ms); 240 frames each of a scroll by 10, 80 and 250 pt and 1.4 screens a frame, driven by the screen's refreshes (turns that ended after their refresh, refreshes missed, the main thread's ms, photos in view without a picture, and what two runs are compared by: the refresh period and the frames begun on an efficiency core); 40 steps at 3 Hz with the viewer covered and 40 with it beside the grid (with how often the main thread stood still for 2 ms and more); the viewer brought forward five times; its cells from 160 to 200 pt and back, twice, then the whole folder in view (`sizes`: the main thread's ms, how much of it it worked, whether that began on an efficiency core, and the ms until every picture wanted is there; it begins at 160 pt whatever was chosen last, and nothing is remembered). It is the app's part alone: whether the window server showed a frame in time, Instruments tells |
| `PEEKABOO_NO_IOSURFACE_SPI=1` | force the public ImageIO path instead of the private IOSurface fast path (`[decode] fast_path = false` in Settings/config) |
| `PEEKABOO_HDR=1` | force gain-map and PQ / HLG photos to HDR (users switch it with `[decode] hdr` in Settings; off by default: 13× the SDR cost) |
| `PEEKABOO_CONFIG=<file>` | use another config file |
| `PEEKABOO_UPDATE_URL=<url>` | read the update manifest from here (a `file://` or `http://` test manifest; nothing is remembered) |
| `defaults delete com.thilllon.Peekaboo PeekabooResumePositions` | every folder opens at its first image again: forgets the photo each folder was left on (`[view] resume`; the self-test and `PEEKABOO_ACTIONS` runs neither resume nor remember) |
| `defaults delete com.thilllon.Peekaboo PeekabooPrintLayoutSeveral` (`…One`) | the next print of several photos (of one) starts with the first layout again instead of the last print's: several are 4 by 5 with their names, one is whole on its page without a caption |
| `defaults delete com.thilllon.Peekaboo PeekabooExportRecipe` | the export sheet starts with the first answers again instead of the last export's: JPEG, full size, quality 85, sRGB, no location, `Export` next to each photo, `{stem}` |
| `defaults delete com.thilllon.Peekaboo PeekabooGridCellSide` | the next thumbnail grid (#115) has cells of 160 pt again instead of the size chosen last |
| `defaults delete com.thilllon.Peekaboo PeekabooImportBackup` | ticking the import's second place asks for the folder again, instead of taking the one that was unticked last (config.toml has only the ticked one) |
| `rm ~/Library/Application\ Support/com.thilllon.Peekaboo/imported` | the import forgets what was imported before: photos trashed in To since come again from a card that still has them |
| `defaults delete com.thilllon.Peekaboo PeekabooFolderAccessRequested` | Peekaboo.app's next launch from Finder, the Dock or `open -a` lists Desktop, Documents and Downloads again; a run of its executable from a shell never does, because macOS would ask for the terminal (traced, with Peekaboo quit first: `open --env PEEKABOO_TRACE=1 --stderr <file> -a build/Peekaboo.app`). macOS prompts only for a folder it has no answer for: `tccutil reset SystemPolicyDownloadsFolder com.thilllon.Peekaboo`, likewise `…DesktopFolder`, `…DocumentsFolder` |
| `peekaboo-bench decode / pipeline [--cold] [--metadata] [--export] / render [--png DIR]` | regression benches (corpus from `PEEKABOO_CORPUS`, built by `mise run corpus`); `pipeline --metadata` runs the metadata sweep (#168) along the traces (with `--corpus` a large folder): compare its hit rate and main-thread time with a run without it; `pipeline --export` does the same while a batch of exports (#127) runs beside them, one photo after another at 2,048 px |
| `peekaboo-bench anim [file …]` | headless animation playback: on-screen duration vs declared delay, late frames, decode per frame, memory |
| `peekaboo-bench config [--runs N] [--processes P] [full \| comments \| dump \| file …]` | config.toml at launch, on the main thread: cold in P fresh processes (default 20; nothing is built before the timer), `ConfigStore()` (the built-in config and keymap) and the first load, then the median of N warm parses and loads; for the full file Peekaboo writes, the same text commented out (the shape of earlier versions' starter file) or any file (read from a temporary copy); `dump` prints the full file. `config --cold <file>` is one such process (it prints both times): start it from a shell loop to compare builds, since a process the bench starts pays ~0.3 ms more in `ConfigStore()` |
| `peekaboo-bench thumbs [file\|folder …] [--size PX\|WxH] [--iters N]` | the steps of a thumbnail (#115) for a box of pixels (default 96, the image list's; `296x256` is the grid's at 160 pt and 2x), per file on a utility thread: the smallest rendition in it (cold and median; blurred where it is too small for the box), the smallest with enough pixels, the image decoded (wall and CPU time); the same made from the viewer's `.preview` and `.screen` tiers, and how long a screenful of rows takes on the list's two lanes each way (default: the corpus and three synthetic 24 MP JPEGs, one with a camera's MPF preview) |
| `peekaboo-bench tiles [--side PT] [--columns N] [--scale S] [--iters N]` | the thumbnail grid's tiles (#115): CPU time (median and fastest tenth) and instructions of `TilePainter` for a cell of a row (default 10 cells of 160 pt at 2x) by what it shows (a name, a Hangul one, both cut, marks, badge and burst, selected, a picture that is opaque, sRGB or not of its place's size, a reject), a page of eight rows painted at once (wall time, and CPU time and instructions a row), the first painter and the first rows of a process that has drawn no text yet, and what a scrolled frame asks of `TileLayout` among 100,000 photos |
| `peekaboo-bench metadata [file\|folder …] [--copies N] [--files N]` | the metadata sweep (#168): `CaptureMetadata.read` per file on one utility thread, cold (fresh APFS clones, not in the page cache) and warm, with the disk bytes each read brings in (and, for RAW files, the read through the primary image, which brings in the embedded previews), then folders of N clones per family (default 5,000): the time to the whole index, cold and warm, and the main thread's share (default: the corpus's RAW, HEIC and JPEG samples; cold-card numbers belong to #169) |
| `peekaboo-bench faces [file\|folder …] [--iters N] [--screen PX]` | the face zoom's search (#105): Vision's face rectangles on each file's screen tier on a utility thread, the process's first search (Vision and its model loaded) apart, then the median per file and the faces found (default: the corpus's `faces/`, `nav/`, `jpeg/` and `formats/`) |
| `peekaboo-bench picks [folder] [--files N]` | picks: reading a folder's Pick, Reject, rating and colour tags (utility QoS: first, warm, after a rescan), the main-thread cost of entering and leaving the picks-only view and other filters (#98), of taking a selection of every photo along to a new set (#115) and of dropping a listing, and on a folder of photos how soon the next photo is sharp after the view or a filter is toggled (at once when it was kept set aside, #149; a folder is only read; default 5,000 synthetic files) |
| `peekaboo-bench import <source> <to> [<backup>] [--files N] [--chunk MB]` | an import (#131) from a card or any folder into a new folder in `<to>` (and one in `<backup>`), deleted at the end: the listing and the plan, a plain read of the same files past the page cache (as fast as an import can be), the import with where its time went, and a second one that finds everything there. Nothing is written to the source |

## Layout

- `Sources/PeekabooCore` — decoding, tiered cache, prefetch scheduler, folder model,
  config/keymap, update verification and install (`Update/`), the thumbnail grid's layout and painter (`Grid/`: rows of
  cells drawn into IOSurfaces on any thread), the layout and the pictures of a print's pages (`Print/`), imports from cards
  (`Import/`: what a source holds, the disks photos go to, the plan, the copier, its report and the record of what was
  imported before). No AppKit. Shared contract types live in `Sources/PeekabooCore/Model`.
- `Sources/CPeekabooDecode` — own C decoders where ImageIO is slow: PNG (system zlib) and the
  first-pass rendition of progressive JPEGs (libjpeg-turbo's libjpeg API, headers from `.deps/`). They parse
  untrusted files: keep every bound checked and the mutation tests (`PNGDecodeTests`, `EarlyRenditionTests`) passing.
- `Sources/CTurboJPEG`, `Sources/CWebP` — module maps for the static libjpeg-turbo and libwebp in `.deps/`.
- `Sources/PeekabooRender` — Metal renderer (zero-copy textures, quality pyramid,
  resampling kernels, progressive refinement).
- `Sources/PeekabooApp` — programmatic AppKit shell (no storyboards, nibs or SwiftUI); `Settings/` is the Settings
  window, which writes config.toml through `ConfigEditor` (minimal text edits) and is built on first use only; `Print/`
  is the pages of a print, which AppKit asks for on a thread of its own, and Peekaboo's section of the print panel;
  `Grid/` is the thumbnail grid's window (`PhotoTiles`: a layer per row of photos, painted off the main thread);
  `Import/` is the import window, built on first use only, how it ejects a card, and what hears of cards that are put in
  (`CardWatch`: made only with `[import] open_on_card`).
- `Sources/PeekabooBench` — `peekaboo-bench` performance regression CLI.
- `Resources/Info.plist` — bundle metadata and document types; `Resources/peekaboo` — CLI launcher shipped in the bundle; `Resources/Peekaboo.sdef` — the commands of AppleScript and Shortcuts (`Sources/PeekabooApp/Commands.swift`); `.mise/tasks/` — dependency, app bundle, DMG, install and release tasks (`.mise/lib/signing.sh`: signing and notarization helpers; `.mise/lib/version.sh`: version and build number of `HEAD`); `.deps/` (gitignored) — what `mise run deps` builds.

## Releases

A version is `YYYYMMDD-<sha6>` of the released commit: its committer day in Asia/Seoul
(`TZ=Asia/Seoul git show -s --format=%cd --date=format-local:%Y%m%d HEAD`) and the first six hex digits of its SHA,
e.g. `20261125-ab2342`. One commit always gets one version, on any machine; there is no same-day counter. It is
`CFBundleShortVersionString` (About panel, `peekaboo --version`, and the Settings window through
`BuildInfo.versionLine`), the disk image `Peekaboo-<version>.dmg`,
the tag `v<version>` and the release title `Peekaboo <version>`. A SHA is not orderable, so `CFBundleVersion` is the
**build number**, `git rev-list --count HEAD` on `main`, and the updater compares only that: a release must have a
higher build than the latest one, and an update must carry the build its `latest.json` names.

One-time setup on the maintainer's Mac (never commit any of it):

1. A **Developer ID Application** certificate in the login keychain: Xcode › Settings › Accounts › the team ›
   Manage Certificates… › + › Developer ID Application (the Account Holder can create it). Check with
   `security find-identity -v -p codesigning`.
2. A **notarytool keychain profile** named `peekaboo` (`NOTARY_PROFILE=` picks another):
   `xcrun notarytool store-credentials peekaboo --key <AuthKey_….p8> --key-id <key ID> --issuer <issuer ID>` for an
   App Store Connect API key (or `--apple-id <Apple ID> --team-id <TEAMID>` with an app-specific password).
3. Optionally `.env.production` (git-ignored, mode 600, keys as in `.env.example`): the release tasks read
   `DEVELOPER_ID_SHA1` (the identity to sign with), `NOTARY_KEYCHAIN_PROFILE` and `APPLE_TEAM_ID` (the team the
   release must be signed by) from it; without it they use the keychain's Developer ID and the profile `peekaboo`.
   A locked screen locks notarytool's keychain item: notarization then uses the App Store Connect API key named there
   (`APP_STORE_CONNECT_API_KEY_PATH`, `…_KEY_ID`, `…_ISSUER_ID`), so a release also runs unattended.

GitHub holds nothing of the signing identity but the certificate's expiry: the secret `DEVELOPER_ID_CERT_NOT_AFTER`
(`YYYY-MM-DDTHH:MM:SSZ`, UTC), which `.github/workflows/cert-expiry.yml` reads monthly or by hand
(`gh workflow run cert-expiry.yml -f threshold_days=<n>`, #55): from 60 days before, it opens one `cert-renewal` issue
with the renewal runbook, assigned to the repository owner, or comments on the open one. GitHub turns the schedule off
after 60 days without repository activity, so keep a calendar reminder too.

`mise run release`, from a clean `main` in sync with `origin/main`:

1. takes the version and build number of `HEAD`; stops if its tag exists or its build is not above the latest
   release's (from that release's `latest.json`);
2. builds `build/Peekaboo.app`, signed with the Developer ID (hardened runtime, no entitlements, secure timestamp);
3. zips it, notarizes the zip, staples the app and zips it again: `Peekaboo-<v>.zip`, the updater's payload;
4. builds `Peekaboo-<v>.dmg` (volume `Peekaboo <v>`, Peekaboo.app alone at its top), signs, notarizes, staples it;
5. writes `latest.json` (`version`, `build`, `minimumSystemVersion`, `url`, `sha256`, `size`, `dmg`, `notes`, `published`);
6. tags the commit it built as `v<version>` (it stops if the checkout changed meanwhile), pushes the tag and publishes the
   GitHub Release with `Peekaboo-<v>.dmg`, `Peekaboo-<v>.zip` and `latest.json`. Every download carries its version: there is
   no unversioned `Peekaboo.dmg`. Notes are generated, or taken from `NOTES_FILE=<file>`. The tagger must be the GitHub
   noreply address (`git config user.email`).

Without a Developer ID it refuses to publish unless `ALLOW_ADHOC=1` (other Macs then need "Open Anyway").
`DRY_RUN=1 mise run release` builds and packages everything (ad-hoc without a certificate) and prints the
notarization, tag and publish commands instead of running them. `mise run app` and `mise run dmg` sign with the
Developer ID when the keychain has one and fall back to ad-hoc for local builds (`SIGN_IDENTITY=-` forces ad-hoc);
a local ad-hoc build carries `get-task-allow` (lldb, Instruments), a release never does. A release-config bundle's
executable is stripped of the linker's debug map (`strip -S`), which names every object file and source folder by
absolute path, the home folder included; the app task refuses to sign one that still contains `/Users/` or `$HOME`
(`.build/release/Peekaboo` keeps the map for lldb).

Installed apps read `https://github.com/thilllon/peekaboo/releases/latest/download/latest.json`
(`Sources/PeekabooApp/Update`, `Sources/PeekabooCore/Update`): keep its fields and the zip layout stable, since every
installed version parses them. The updater is set up 1 s after launch (0.3 ms), touches the network and the disk
only from 11 s on and never on the main thread, and installs only a download whose SHA-256 matches and whose
signature carries the running app's identifier and team, and only while no other process runs the bundle (another
account's Peekaboo too, which it does not wait for: that version then installs at a later quit, #135).

There is always one Peekaboo.app (`Sources/PeekabooCore/Update/AppInstall.swift`,
`Sources/PeekabooApp/Update/Installation.swift`): a copy started from a disk image (a read-only volume under
`/Volumes`) or an App Translocation path first says what it finds in both Applications folders and asks, in one alert
with the app's icon that names the versions (`Installation.question`; the state comes from `AppInstall.find`, which
`install` decides by too, read off the main thread): nothing installed (Install / Quit), an older build (Replace /
Quit), the same build (Open / Reinstall, or Open / Quit when this user may not replace that copy) or a newer one (Open
It / Quit). Quit installs and opens nothing and leaves the disk image as it is. An older build is never opened
instead, so only this build or a newer one ever gets `--eject-disk-images`: 20261126-6c7b06 and 517cb0 eject the disk
images of other accounts too (they predate #95), and 517cb0 and later would stage the newer copy from the image still
mounted and install it after all. After the answer it runs as before: it installs itself into `/Applications`
(`~/Applications` when it may not replace the Peekaboo there), verified like an update and without its quarantine flag,
after quitting an older copy that runs there (Reinstall replaces the copy of the same build where it is, quitting it
too; one that another account runs is neither quit nor waited for: the install fails at once and says so, #135); a
newer copy in either Applications folder is kept instead. It opens its files in the installed copy with
`--eject-disk-images=<pid>` (and `--kept-newer` when it installed nothing), or in the copy that runs in this session
(`NSRunningApplication`: never another account's, which the process scan names too), and quits; the installed copy
quits the older copies that run from the disk images and ejects every read-only disk image this user mounted with a
Peekaboo.app of this bundle identifier at its top. A disk image another account mounted is never ejected, nor
installed from (below):
`statfs`'s `f_owner` names the user who mounted a volume (`AppInstall.Volume.owner`), while `st_uid` cannot tell, as
disk images are mounted with `MNT_IGNORE_OWNERSHIP` (#90).
The disk image holds Peekaboo.app alone (`mise run dmg`, #139): no Applications link, onto which a drag copied the app
over the installed copy behind Peekaboo's back. Keep that layout (Peekaboo.app at the top of the volume) and those
arguments stable: every released version relies on them. main.swift decides before any warm-up: a normal launch pays
two C string comparisons on `argv[0]` for it, a copy on a writable drive under `/Volumes` one `statfs` more. To try it,
open the app from a disk image of `mise run dmg`: it asks, then replaces `/Applications/Peekaboo.app`.

A freshly downloaded copy never gets that far while another Peekaboo runs: it is quarantined and was never opened, so
Finder hands its launch to Gatekeeper (CoreServicesUIAgent), which only brings the running copy to the front
(`SETFRONT`). So the running copy acts (`Sources/PeekabooApp/Update/DiskImageUpdate.swift`): from a second after
launch it watches the mounts (observers registered on a utility queue), and the newer Peekaboo.app of this identifier
at the top of a disk image under `/Volumes` (DiskArbitration's device model: no other volume is read, so no privacy
prompt) is staged like a download (`AppInstall.stage`: the updater's staging folder, verified against the running
app's Developer ID requirement and the macOS it needs, then cleared of its quarantine flag; a Peekaboo.app that is a
symbolic link, an ad-hoc signed app and a version whose install failed here before are left, unless that install found
the app in use, #135). The next activation,
which is what that double-click causes (one while the mount is still being looked at waits for it; a plain click back
into the window too), asks first: "Peekaboo <new> is on the disk image. Replace <old> with it now?" (Replace and
Restart / Later; no default button, so a Return typed for the viewer answers nothing, and Escape is Later). Replace and
Restart has the update installer swap it in and relaunch the app on the photo shown, if it still exists, with
`--eject-disk-images=<installer pid>` (only after a successful install). Later leaves it for the quit, and only a
newer copy is asked about again; an activation costs one flag check again until then. Quitting installs it without a
relaunch, asked about or not. The updater's ready download wins when it is as new or newer and installs on that quit
anyway (auto-install, or asked for): both answers then install it, and the question names it. There is never a second
installer. No question and no hand-over in tests (headless), the self-test, scripted runs, an installing copy, an app
that cannot replace itself, while a background file operation runs or a menu or modal panel is up. Both alerts go
through hooks (`Installation.Hooks.ask`, `DiskImageUpdate.Hooks.ask`, shown by `InstallAlert`): tests answer them and
never show one (`InstallAlertTests` builds each alert without running it). To try it, run a Developer ID build from
`/Applications` and open a newer, quarantined disk image (a download, or `xattr -w com.apple.quarantine …` on one of
`mise run dmg`). Releases up to 20261126-6c7b06 cannot do this: quit them before opening a newer one.

## Performance rules

- Nothing slow on the main thread: no decoding, colour conversion, file I/O or large allocations.
- Optional UI (the Settings window, its panes) is built when first used, never at launch. AppKit buttons and pop-ups
  cost ~1 ms each to create: draw repeated controls (the shortcut editor's key caps) instead of building them per row.
- Never assign a large `CGImage` to `CALayer.contents` (Core Animation converts it on the main
  thread, 58–323 ms per 24 MP image). Everything on screen goes through the Metal renderer.
- Decode into `PixelBuffer` (shared `MTLBuffer`) and wrap it as a texture without copying.
  Keep the `PixelBuffer` alive until every command buffer reading it has completed.
- Progressive tiers (`preview` → `screen` → `full`) share one geometry, so a refinement never
  shifts or rescales the picture.
- Measure before and after performance work (`PEEKABOO_TRACE=1`, `peekaboo-bench`) and put the
  numbers in the PR description.

## Code conventions

- Swift 6.4 toolchain in Swift 5 language mode; deployment target macOS 14 (Apple Silicon). Newer APIs go behind
  `if #available(macOS 15 / 26, *)` with the newest path first, so macOS 26 runs exactly the code it ran before;
  never put the check in a per-pixel or per-frame loop. C code is built for the same target (`mise run deps`,
  SwiftPM C targets); the linker must not warn about objects "built for newer macOS". The binaries record SDK 26.0
  (see `linkedSDK` in Package.swift). Metal source compiled at runtime must stay within MSL 3.1, macOS 14's newest:
  add every such source to `testShadersCompileAsMetal31ForMacOS14`.
- Tests that need Metal, a display or the benchmark corpus must `XCTSkip` when it is unavailable.
- Tests never show a window or take the keyboard focus: derive window tests from `ViewerTestCase` (`.prohibited`
  activation policy; a test fails if the process activates, a window comes on screen, or the test leaves a window
  open) and build controllers with `presentation: .headless` (ordered in transparent and off every screen, never
  key; frames still render). A closure that a test gives its viewer holds the viewer weakly or `unowned`: a viewer that
  outlives its test goes on listing and reading under the tests after it, so the test that left it fails. They never
  install, open, eject or quit anything either, nor show an alert: only main.swift (which tests never run) starts an
  installation, a headless app delegate never ejects, and tests of that flow fake the `Installation`,
  `DiskImageUpdate` and `DiskImageEjector` hooks, answering the install questions
  themselves. They never look for cards: `AppDelegate.importHooks` asks nothing headless, and a test
  of an import (`ImportMac`) makes its cards, its disks and its record of earlier imports from folders and files of its own, and ejects
  them itself: the real `ejector` is nil in a test's process.
  They never copy to the user's pasteboard: a headless viewer has one of its own (`FileActions.pasteboard`), and the user's
  stops a test's process. They never begin a drag (`beginDragOut`), nor show files in Finder (`revealFiles`). They never
  print, nor show the print panel: `FileActions.runPrint` stops a test's process, and `PrintTests.savePDF` alone runs a
  print, to a file in the test's folder.
- Prefer Apple frameworks (ImageIO, Metal, Accelerate) and static C libraries over new
  dependencies.
- config.toml lists every setting and the whole default keymap, generated from the code (`ConfigFile.settings`,
  `Keymap.defaultGroups`): never a default that only the code knows. A new setting is a `ConfigFile.Setting` (with
  its parser case), a new default key binding a `DefaultBinding` in its group, each with the next file generation
  (`generation: n`, `.since(n)`) and `ConfigFile.generation` raised to it, so that full files written before get it
  appended once (docs/CONFIG.md › Later versions); `ConfigFileTests.testGenerationOneIsFrozen` fails otherwise.
