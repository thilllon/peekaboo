# Configuring Peekaboo

Peekaboo reads one TOML file. The file Peekaboo writes shows the whole configuration: every setting
below, active, at its built-in default and with a comment, and the whole [default keymap](#default-keymap)
in `[keys]` and `[keys.zoomed]`. It is generated from the code's defaults, so the two never disagree.
Change a value in place; a setting you delete keeps its built-in default, and a key you delete from
`[keys]` is unbound (an empty or missing file still means "all defaults"). Press **⌘,** (`app.config`)
for the [Settings window](#the-settings-window), which changes every setting below and writes this file
for you. Peekaboo › Open config.toml (`app.config_file`) creates the file if there is none and opens it
in your default editor.

- [Where the file lives](#where-the-file-lives)
- [Later versions](#later-versions)
- [Reloading and errors](#reloading-and-errors)
- [The Settings window](#the-settings-window)
- [Settings](#settings)
- [Key bindings](#key-bindings)
- [Chord syntax](#chord-syntax)
- [Actions](#actions)
- [Default keymap](#default-keymap)
- [File actions in detail](#file-actions-in-detail)
- [Examples](#examples)

## Where the file lives

The first of these that is set wins:

1. `$PEEKABOO_CONFIG` (a full path to the file; `~` is expanded)
2. `$XDG_CONFIG_HOME/peekaboo/config.toml`
3. `~/.config/peekaboo/config.toml`

Peekaboo writes the file when you change something in the Settings window, and `app.config_file`
creates it when it does not exist yet. On its own it only brings a file it wrote up to date, a second
after launch (never before the first image is on screen, never on the main thread), as
[below](#later-versions); every other file is left as it is. A symbolic link stays a link (the file it
points to is written, with its permissions), and every write is atomic.

## Later versions

Every setting and default key binding belongs to a **generation** of the file; the file records its
own in `[keymap] generation`. When a later version adds settings or default keys (a new action's key),
it raises the generation, and when it finds a file of an older one it appends, once:

- each new setting the file does not have, with its default and comment (in a table of its own at the end of the
  file when the file has no such table);
- each new default binding, unless the file already uses its key (in either table, `"none"` included)
  or the key starts a sequence of the file or is the start of one (the vim layer's included, when it
  is on). Until the file is written, the new binding applies already.

The generation is then raised, so a binding you deleted never comes back, and nothing changes in
effect: the file must load as the same configuration, or it is not written. A file whose values you
changed keeps them, also when a later version changes a default: the file lists every value, so the
value it lists is the one in effect.

| Generation | Adds |
|---|---|
| 1 | the first full file: every setting and default key |
| 2 | `"view.image_list" = "t"`, the [image list](#navigation-and-view)'s key |
| 3 | `[view] resume = true` ([resume](#resume)) |
| 4 | `[cull]` `target` and `min_rating`, the [cull counter](#picks)'s; `"meta.auto_advance" = "a"`, the key that turns [auto-advance](#picks) on and off |
| 5 | `"view.filter:same" = "shift+v"`, the [filter](#filters)'s key: the photos with the label of the photo on screen |
| 6 | `[general] recursive = true` ([subfolders](#subfolders)); `"nav.next_folder" = "opt+down"` and `"nav.prev_folder" = "opt+up"` |
| 7 | `"file.trash_rejects" = "cmd+shift+backspace"`, the key that moves [every reject](#picks) to the Trash |
| 8 | `[decode] embedded_jpeg = true` ([RAW at 100 %](#raw-at-100-)); `"view.raw" = "j"`, the key that shows the photo's RAW decode, a RAW+JPEG pair's too (not added with the vim layer on, whose `j` it is) |
| 9 | `[view] pixel_grid = true` and `"view.pixel_grid" = "'"`, the pixel grid's setting and key |
| 10 | `[view] fit = "always"`, the [fit](#settings) that enlarges a photo smaller than the window (`"shrink"` shows it at 100 %) |
| 11 | ``"zoom.hold" = "`"``, the key that shows the photo at 100 % around the pointer while it is held |
| 12 | `[view]` `resample_filter = "lanczos3"`, `sharpness = 0.0` and `anti_ringing = true`, the [high-quality re-render](#settings)'s kernel |
| 13 | `[general] pair_raw_jpeg = true` ([RAW+JPEG pairs](#rawjpeg-pairs-and-sidecars)) |
| 14 | `[view] face_zoom = true` and `"zoom.face" = "shift+f"`, the [face zoom](#face-zoom)'s setting and key |
| 15 | `"view.compare:2" = "shift+s"` and `"view.compare:4" = "shift+d"`, the keys of [compare](#compare) |
| 16 | `[cull] burst_gap = 2.0`, `"nav.next_burst" = "opt+right"`, `"nav.prev_burst" = "opt+left"` and `"view.bursts" = "shift+b"`: the [bursts](#bursts)' gap and keys |
| 17 | `[rating] xmp = false` ([XMP ratings](#xmp-ratings)) |
| 18 | `[general] sort = "name"` and `wrap = false` ([order and wrap](#order-and-wrap)). A file of an earlier generation keeps its header, whose list of planned settings still names `general.sort` and `general.wrap`: they are read now, as the lines appended to `[general]` say |
| 19 | `[slideshow]` `interval = 3.0`, `loop = true` and `shuffle = false`, and `"view.slideshow" = "cmd+shift+f"`: the [slideshow](#slideshow)'s settings and key |
| 20 | `"file.share" = "cmd+shift+s"`, the key of the [share sheet](#share-drag-out-and-the-context-menu) |
| 21 | `"view.sync_clock" = "shift+o"`, the key that lines up a camera's clock for the [capture-time order](#capture-time-order) |
| 22 | `[view] exposure_boost = 1.0` and `"view.histogram" = "opt+h"`, `"view.clipping" = "opt+c"`, `"view.focus_peaking" = "opt+f"`, `"view.exposure_boost" = "opt+e"`: the [inspection overlays](#inspection-overlays)' setting and keys |
| 23 | `"view.metadata" = "cmd+i"`, the key of the [metadata window](#metadata-window) |
| 24 | `"zoom.af_point" = "shift+a"`, the key of the [AF point zoom](#af-point-zoom) |
| 25 | `"file.rename" = "f2"` and `"batch.picks:file.rename" = "shift+f2"`, the keys of [renaming](#rename) |
| 26 | `[general] merge_folders = false` ([one timeline](#one-timeline-from-several-folders)) |
| 27 | `"view.hdr" = "opt+d"`, the key of [HDR for one photo](#hdr-for-one-photo) |
| 28 | `[hud] font_size = 12.0`, the size of the overlay's text (files of earlier versions still name it as planned in their opening comment; it is read now) |
| 29 | `"file.print" = "cmd+p"` and `"batch.picks:file.print" = "cmd+shift+p"`, the keys of [printing](#print) |
| 30 | `"view.grid" = "shift+t"`, the key of the [thumbnail grid](#navigation-and-view) |
| 31 | `"file.save_rotation" = "cmd+s"`, the key that [saves the rotation](#save-the-rotation) on screen into the JPEG |
| 32 | `[import]` `to = "~/Pictures"` and `folder = "{date}"`, and `"app.import" = "cmd+shift+i"`: where the [import window](#import) copies cards to, and its key |
| 33 | `"file.export" = "cmd+e"` and `"batch.picks:file.export" = "cmd+shift+e"`, the keys of [exporting](#export) |
| 34 | `"select.all" = "cmd+a"`, `"select.none" = "cmd+shift+a"`, `"select.invert" = "cmd+opt+i"` and `"select.again" = "cmd+opt+a"`, the keys of the [selection in the thumbnail grid](#selecting-in-the-grid) |
| 35 | `[import]` `backup = ""`: a second folder that the [import window](#import) copies every photo to |
| 36 | `[import]` `open_on_card = false`: whether the [import window](#import) opens when a card is put in |

A starter file of an earlier version (every setting commented out, so it changes nothing) is
rewritten as the full file, if it is exactly as that version wrote it (a byte order mark, CRLF line
ends and blank lines at the end aside). Anything of yours keeps the file as it is: an active line, a
comment you added, a commented-out value you changed, a line you deleted; and so does an error, or
text that is not UTF-8. A file without a generation (a file of overrides of an earlier version, or one
you wrote) gets nothing appended: the built-in keymap and the built-in defaults of a later version
reach it as before. A full file with `[keymap] defaults = true` gets the same as one with `false`: its
new keys work through the built-in keymap until then, and the file still lists every default key when
you turn `defaults` off. In the built-in keymap, a key that a later generation added gives way to a
sequence of the file's that starts with it (or to a key of the file that starts its sequence): it is
not bound there, so a file that loaded before that version still loads, as it is. A key of the first
generation must still be unbound with `"none"` to start a sequence.

## Reloading and errors

Saving the file applies it immediately. Peekaboo watches both the file and its folder, so in-place
writes and atomic saves (vim, VS Code, BBEdit, TextEdit) are both picked up. `app.reload_config`
re-reads it on demand.

A file with a mistake is **not applied**: the previous configuration stays active, and a toast names
the first problem with its line number, for example:

```
config.toml:17: unknown action "nav.nxt" (did you mean "nav.next"?)
```

Wrong value types, values out of range, unknown chords, unknown actions, unknown move/copy slots, a
chord bound twice in the same table, sequence conflicts and TOML syntax errors are all errors.

Unknown tables and unknown keys (a typo, or a setting from a newer version) are **warnings**: they are
skipped, the rest of the file is applied, and a toast names them with their line numbers:

```
config.toml:3: ignored unknown key "view.upscale_filter" (+1 more)
```

The file names the settings that are planned but not read yet (such as `[general]` `include_hidden`) only in
a comment, so it loads without a warning, and so does every example in it uncommented.

### TOML subset

The file is standard TOML, limited to what the schema needs: `# comments`, `[table]` headers, bare,
quoted and dotted keys, basic strings (`"…"` with `\" \\ \n \t \uXXXX` escapes), literal strings
(`'…'`), integers, floats, booleans and arrays (which may span lines and end with a comma, and nest
up to 32 deep).
Multi-line strings, inline tables, arrays of tables and dates are not supported and are reported as
errors. A key made of anything other than letters, digits, `_` and `-` must be quoted:
`"cmd+," = "app.config"`, `"?" = "view.help"`, `"g g" = "nav.first"`.

## The Settings window

⌘, opens it; it is built the first time you open it, so it costs nothing at launch. Its panes cover every
key of this page: General (default viewer per image type, the config file, the version), Viewer (the slideshow
too), Keyboard, Files (move/copy slots, open-with apps, ratings, the cull counter's target and rating), Performance
(memory, HDR decoding, the fast decode path, the camera JPEG of RAWs at 100 %, trace logging) and Updates
(`[updates]`, **Check Now** and the updater's status line, the version). Only `[import]` is not there: the
[import window](#import) shows and writes it.

The file stays the single source of truth. A change in the window is written at once as a minimal edit:
only the changed line moves, your comments, order and spacing stay, and the value is replaced in place,
its comment kept (`background = "black"` becomes `background = "gray"`). An untouched starter file of an
earlier version first becomes the full file; in a file of yours where a setting's line is commented out,
that line is uncommented in place. A change that would leave the file with an error is not
written, and while the file has an error (from an edit in your editor) the window shows it and waits
until it is fixed; a file that is not UTF-8 text is never rewritten. Saving the file in an editor
updates the window.

**Keyboard.** Every action is listed with its keys, for the normal and the zoomed-in context. Click **+** and
press the new keys or another mouse button (Esc cancels); recording matches the physical key like the viewer,
so it works under any input method. A key another action uses is named (`F is used by “Full Screen”`); press
it again (or click Move) to move it. A key that starts a sequence, or a sequence it starts, is freed the same
way. A key's menu changes or removes it (keys a row has no room for are in the menu of its **…**), ↺ resets an
action to its built-in keys, and Reset All resets them all. How the file changes depends on its
[form](#key-bindings):

- In the file Peekaboo writes, which lists the keymap: a new key joins its action's line
  (`"view.fullscreen" = ["f", "return", "ctrl+cmd+f", "g"]`, or a new line for an action that has none),
  removing a key deletes it from its line (the line too, when it was the last one), Change… puts the new
  key in the old one's place, ↺ writes the action's default line back, and Reset All writes `[keys]` and
  `[keys.zoomed]` anew with the default lines. A key the vim layer adds is removed with `"h" = "none"`;
  where a line of the file holds a key of the vim layer (`"view.play_pause" = "k"`), removing or moving it
  gives the key to the vim layer, as deleting it in an editor does.
- In an older file of overrides (`defaults = true`): moving a key writes `"f" = "file.copy_name"`,
  removing a built-in key writes `"tab" = "none"`, removing your own deletes its entry, and Reset All
  removes every entry of `[keys]` and `[keys.zoomed]`.

The first checkbox is `[keymap] defaults`: off (as Peekaboo writes the file), config.toml's keys are the
whole keymap; on, the built-in shortcuts it does not list apply too. Actions with an argument
(`file.move:keep`, `meta.rate:4`, `nav.jump:+5`, `exec:…`) are added by typing their id. Sequences
(`"g g"`), and [swipes and clicks](#swipes-clicks-and-mouse-buttons), which work the window itself, are
shown and can be removed, but are written in the file.

## Settings

| Key | Default | Values |
|---|---|---|
| `[general]` `recursive` | `true` | a folder opened alone browses the photos of its subfolders too, its own first (see [subfolders](#subfolders)); `false`: the folder's own photos only |
| `[general]` `pair_raw_jpeg` | `true` | a RAW and a JPEG of the same name are one photo, shown as the JPEG (`j`: the RAW's decode); a move, a copy or the Trash takes the RAW along (see [RAW+JPEG pairs](#rawjpeg-pairs-and-sidecars)); `false`: two photos |
| `[general]` `sort` | `"name"` | the order a folder's photos are browsed in (see [order and wrap](#order-and-wrap)): `"name"` (as Finder sorts names), `"modified"` (modification date, oldest first), `"size"` (smallest first) or `"captured"` ([capture time](#capture-time-order), oldest first); each with `-desc` for the reverse: `"name-desc"`, `"modified-desc"` (newest first), `"size-desc"`, `"captured-desc"` |
| `[general]` `wrap` | `false` | `true`: `nav.next` on the last photo goes to the first and `nav.prev` on the first to the last (see [order and wrap](#order-and-wrap)) |
| `[general]` `merge_folders` | `false` | `true`: with `sort = "captured"` or `"captured-desc"`, the photos of a folder and its subfolders, or of several folders opened together, are browsed as [one timeline](#one-timeline-from-several-folders) instead of folder after folder; nothing changes in the other orders |
| `[view]` `background` | `"black"` | `"black"`, `"gray"`, `"checker"` (cycle with `b`) |
| `[view]` `keep_zoom` | `false` | keep zoom and pan when moving to another image (toggle with `shift+z`) |
| `[view]` `zoom_step` | `1.25` | factor of one `zoom.in` / `zoom.out` step, 1.01–8 |
| `[view]` `refine_delay_ms` | `90` | pause after a zoom gesture before the high-quality re-render, 0–2000 |
| `[view]` `resume` | `true` | a folder opens at the photo last shown in it, a file as itself (see [resume](#resume)); `false`: at its first image, and nothing is remembered |
| `[view]` `pixel_grid` | `true` | a grid between the image's pixels at a zoom of 800 % and beyond (once the full-resolution image is on screen; never below 800 %). Never at fit or fill, which also enlarge an image smaller than the window, such as an icon, that far: it opens without the grid, which appears when you zoom in; `false`: none. `'` (`view.pixel_grid`) turns it on and off for the session, without writing this file |
| `[view]` `fit` | `"always"` | the fit a photo opens at and `zoom.fit` goes to: `"always"` fits every photo to the window, enlarging a smaller one; `"shrink"` shrinks a larger photo to the window and shows a smaller one at 100 % (`zoom.toggle` then enlarges it to the window, and back) |
| `[view]` `resample_filter` | `"lanczos3"` | the kernel of the high-quality re-render that draws a settled view zoomed out or in (not at exactly 100 %, nor from 400 %, which draws sharp pixels), shrinking and enlarging alike. It is the final resample: below 50 % the half-size steps before it stay Lanczos-3. One of `"lanczos3"` (Lanczos-3, as a direct offline resample), `"crisp"` (Magic Kernel Sharp 2013: sharpens slightly) or `"soft"` (Mitchell–Netravali: softer, less ringing). Only kernels that re-render a 3456×2234 frame within the 3.5 ms GPU budget are offered: crisp and soft cost less than Lanczos-3. `view.upscale_filter`, which files before [generation](#later-versions) 12 listed as planned, is not read: a value set there is skipped with a warning |
| `[view]` `sharpness` | `0.0` | −2 to 2: that kernel narrower (sharper, positive) or wider (softer, negative), 5 % per step; −2 costs about 5 % more GPU time |
| `[view]` `anti_ringing` | `true` | keep that kernel's halos at hard edges within the neighbouring pixels (halves them); `false`: the kernel as it is |
| `[view]` `face_zoom` | `true` | look for faces in the photo on screen and the two on each side, in the background, for the [face zoom](#face-zoom) (`shift+f`, `zoom.face`); `false`: no face is looked for, and the key says so |
| `[view]` `exposure_boost` | `1.0` | 0.25 to 4: the stops the [exposure boost](#inspection-overlays) (`opt+e`, `view.exposure_boost`) brightens the view by, for viewing only; the file never changes |
| `[fullscreen]` `mode` | `"instant"` | `"instant"` (borderless, no Space animation) or `"native"` (macOS full-screen Space) |
| `[fullscreen]` `avoid_notch` | `true` | keep the image below the camera housing on notched displays |
| `[hud]` `mode` | `"minimal"` | `"off"`, `"minimal"`, `"full"` (cycle with `i`) |
| `[hud]` `font_size` | `12.0` | points of the info line's text, 9–36. The details, the badge, toasts, messages, the help and compare's labels follow in proportion, their padding with them. What would not fit the window at that size (the help above all, which lists every key) is drawn as large as fits |
| `[cache]` `memory_mb` | `"auto"` | decoded-image memory budget in MB (64–1048576), or `"auto"` to derive it from installed memory |
| `[rating]` `storage` | `"finder-tags"` | `"finder-tags"` or `"none"` (turns ratings, labels and flags off, and with them [picks](#picks), the cull counter and the [filter](#filters)) |
| `[rating]` `star` | `"★"` | the character a rating is spelled with: 3 stars is the Finder tag `★★★` |
| `[rating]` `auto_advance` | `false` | `true`: plain `0`–`9`, `p`, `x`, `u` also go to the next image (`shift+` always does), in the [direction of travel](#picks); in a file that lists the keymap (`defaults = false`) or that Peekaboo wrote (it has a `generation`), the file's own bindings of those keys to a rating, label or flag. `a` (`meta.auto_advance`) turns it on and off for the session, on the same keys, without writing this file |
| `[rating]` `xmp` | `false` | `true`: [XMP ratings](#xmp-ratings): a photo's own rating (a RAW's XMP sidecar, else the camera's or an editor's in the file) counts, filters and shows when it has no Finder tag rating, and a camera RAW's rating, label and flag also go to its sidecar (`IMG_0001.xmp`), in the background. Originals are never rewritten |
| `[cull]` `target` | `0` | the number of picks to cull down to, 0–100000: the HUD counts the picks against it (`Picks 37/40`) and the action that reaches it says so (see [picks](#picks)); `0`: no target |
| `[cull]` `min_rating` | `3` | the HUD counts the photos rated this many stars or more, 1–5 (`★3+ 112`); `0`: no such count |
| `[cull]` `burst_gap` | `2.0` | seconds, 0–3600: photos next to each other in the browsing set that one camera took at most this far apart are one [burst](#bursts) |
| `[slideshow]` `interval` | `3.0` | seconds each photo stays on screen in the [slideshow](#slideshow), 0.5–3600 |
| `[slideshow]` `loop` | `true` | after the last photo the slideshow starts again at the first; `false`: it stops there |
| `[slideshow]` `shuffle` | `false` | play the photos browsed in a random order, from the photo on screen (not in the [burst view](#bursts), which plays a burst in its order) |
| `[import]` `to` | `"~/Pictures"` | the folder that the [import window](#import) copies photos to: a full path, or one in your home folder (`~/…`) |
| `[import]` `folder` | `"{date}"` | the folder it makes there, from `{date}` (`2026-12-26`), `{year}`, `{month}`, `{day}` and `{card}` (the card's name); `/` makes a folder inside a folder, `""` makes none ([names](#import)) |
| `[import]` `backup` | `""` | a second folder, best on another disk, that every photo is copied to as well, from the same read of the card ([two disks](#import)): a full path, or one in your home folder; `""`: none. The checkbox under **To** writes it |
| `[import]` `open_on_card` | `false` | open the [import window](#import) when a card is put in while Peekaboo runs ([when it does not](#cards-that-open-the-window)). The checkbox at the bottom of the window writes it |
| `[keymap]` `defaults` | `true` (`false` in the file Peekaboo writes) | `false`: the file's `[keys]` and `[keys.zoomed]` are the whole keymap (and the vim layer, if on); `true`: the built-in keymap, with `[keys]` on top (see [key bindings](#key-bindings)) |
| `[keymap]` `vim` | `false` | add the [vim layer](#vim-layer): with `defaults = false` on the keys the file leaves free, with `true` on top of the built-in keymap |
| `[keymap]` `generation` | none (`36` in the file Peekaboo writes) | which settings and default keys of later versions the file has; Peekaboo raises it when it appends them ([later versions](#later-versions)). Leave it as it is |
| `[decode]` `hdr` | `false` | decode gain-map photos (iPhone HDR, Apple gain-map JPEG/HEIC) and PQ / HLG images (10-bit HDR HEIF from cameras, HDR AVIF and PNG) to HDR for EDR displays; 10–15× the decode time of the SDR picture. Off, PQ / HLG images show ImageIO's tone-mapped SDR rendition. Turning it on or off decodes the image on screen again. `opt+d` (`view.hdr`) switches the photo on screen alone ([HDR for one photo](#hdr-for-one-photo)). `PEEKABOO_HDR=1` turns it on regardless |
| `[decode]` `fast_path` | `true` | decode through ImageIO's private IOSurface entry point (zero-copy, both hardware JPEG engines, native YCbCr for HEIF / AVIF); `false` uses the public path only, to compare or work around a decoding problem. `PEEKABOO_NO_IOSURFACE_SPI=1` turns it off regardless |
| `[decode]` `embedded_jpeg` | `true` | a camera RAW at 100 % and beyond shows the full-size JPEG the camera embedded in it, when it has one, instead of its RAW decode (see [RAW at 100 %](#raw-at-100-)); `false`: always the RAW decode. `j` (`view.raw`) switches the photo on screen either way |
| `[debug]` `trace` | `false` | timestamped trace lines on stderr (decode paths and times, scheduling, frames). `PEEKABOO_TRACE=1` turns it on regardless, from the first line of the launch |
| `[updates]` `check` | `true` | look for a new release when online: 10 s after launch at the earliest, then every 6 h and when the network comes back, at most once an hour (see [updates](#updates)) |
| `[updates]` `auto_install` | `true` | download a new release in the background, verify it and install it when Peekaboo quits; `false` only tells you about it |
| `[slots]` *name* | none | a folder for `file.move:<name>` / `file.copy:<name>` (see [destinations](#move-and-copy)) |
| `[apps]` *name* | none | an app for `file.open_with:<name>`: a bundle id, an app name or a path |

`[slots]` named `1`…`9` are what `opt+1`…`opt+9` (move) and `opt+shift+1`…`opt+shift+9` (copy) use;
a binding may name them whether they are set or not (unset, using one says so). `[apps] editor` is
what `e` opens.

### Subfolders

A folder opened alone (dropped on the window or the Dock icon, chosen with ⌘O, opened from Finder, Open Recent or with
`peekaboo <folder>`) browses the photos of its subfolders too (`[general] recursive`, on by default; Settings › Viewer ›
Folders): its own photos first, then each subfolder's, depth first, every level in Finder order (`Wedding`,
`Wedding/Ceremony`, `Wedding/Ceremony/Card 2`, `Wedding/Ceremony/Card 10`, `Wedding/Reception`). Once the photos come
from more than one folder, the HUD, the title and the image list name each photo's folder by its path under the folder
opened (`Ceremony/Card 2 › IMG_0042.jpg`; the folder's own photos after its name). While they come from one folder they
keep their plain names, as in a folder opened alone.

Left out are hidden folders, packages (an app, a Photos library, …), symbolic links to folders (never followed, so no
folder comes back through one; a folder reached twice by a hard link is listed once), and the folders the file
operations move and copy photos to: a slot's or a binding's relative path (`./_keep`, `../Selects`: that folder next to
any photo of the tree; a [batch](#batches)'s too, `batch.picks:file.move:./_keep`), one inside the tree by its full
path, the folder of an [export](#export) key, a batch's too (`./Export` when it names none), a folder a move, copy or export made this
session (also with the folder panel's New Folder), and a folder of the tree that held none of its photos when one of them put
photos there (an empty `Selects`). A photo moved to `./_keep` leaves the
set, as it leaves one folder, and stays out when the folder is opened again; copying the picks into a folder of the tree
never brings the copies into the set. A move into a folder that has photos of the set keeps the photo in the set, at its
new place.

The first photo shows as soon as its folder is listed: the folder's own, or when it has none, the first one of the first
subfolder that has any (at launch, a search of more than a few dozen folders without photos goes on in the background,
so the launch never waits for it). The other folders are listed in the background and join the end of the set in
batches; meanwhile the HUD counts the photos so far (`12/3400…`), and the [filters](#filters) (the picks-only view's
included), the cull counter and copying the picks wait for the whole set (`Still listing the folders`, as `opt+down`
says when the next folder is still to come). Opening something else stops the listing. A tree of more than 100,000
photos or 10,000 folders shows the first ones and says so in a toast: open a subfolder for the rest. (What shows stays:
a subfolder that grows past that while it is browsed shows whole.) A folder Peekaboo
may not read says how to allow it, and once allowed opens with its subfolders. Of several folders opened together, one
that cannot be read says why in a toast while the others show, and joins them once it can be.

`opt+down` (`nav.next_folder`) and `opt+up` (`nav.prev_folder`) go to the first photo of the next and previous folder
that has any (with a [filter](#filters) on, the first photo it keeps there: in the picks-only view, its first pick);
they also go through several folders opened together. In folders merged into
[one timeline](#one-timeline-from-several-folders) they go to the nearest photo of another folder.

The rest works across the tree as in one folder: picks and the cull counter, the filters and copying the picks,
file operations and their undo (which puts a photo back at its place in its folder), the image list, [resume](#resume)
(the folder opened is the one remembered; a photo of a subfolder by its path under it) and Open Recent (which lists the
folder opened). One FSEvents stream watches every folder of the tree, also while its subfolders hold no photos yet: a
photo added, removed, renamed or rewritten in any of them, and a subfolder made, removed or renamed (in Finder, by an
import, also in a folder that had none), update the set; the photo on screen stays. A pick, a reject or a rating (a
Finder tag) lists nothing again.

### RAW+JPEG pairs and sidecars

Shot RAW+JPEG, a RAW and a JPEG with the same name stem (`IMG_0042.CR3` and `IMG_0042.JPG`, any RAW Peekaboo opens and
`.jpg`, `.jpeg` or `.jpe`) are one photo (`[general] pair_raw_jpeg`, on by default; Settings › Viewer › Folders): one
step, one decision. The JPEG is the one shown: the camera's JPEG decodes at the screen's size at once, while the RAW's
embedded preview is the same JPEG behind the RAW's container, or a smaller one. `j` (`view.raw`) shows the RAW's decode
instead (see [RAW at 100 %](#raw-at-100-)). Opening the RAW from Finder opens the pair, set to its RAW's decode. The HUD,
the image list and the counters name the JPEG; Finder tags (ratings, labels, Pick and Reject) are written to it. A RAW you
marked before its JPEG came (from the other card, during an [import](#import)) keeps its marks: the JPEG gets its
tags, unless it has its own. That happens once: marks you change on the pair are the JPEG's, and when the JPEG goes and is
written anew, the RAW's old ones do not come back.

An `.xmp` sidecar goes with the photo it describes, paired or not: `IMG_0042.xmp` with the pair, else with the RAW of
that stem, else with the one image of that stem; `IMG_0042.CR3.xmp` with that file (its pair, when it has one).

The Trash, a move, a copy, [every reject](#picks) at once and copying the picks take the photo's RAW and sidecars along,
in the background: the next photo shows at once, the folder's listings wait until they are done (none shows the RAW
alone meanwhile), and one ⌘Z puts them all back. They go to the Trash only, never deleted: `file.delete` deletes the
photo on screen (its alert names the companions) and moves its RAW and sidecars to the Trash, and ⌘Z puts those back.
A move or a copy keeps the photo and its companions under one name stem: when the destination has any of their names
already, all of them take the first free one (`IMG_0042 2.JPG` with `IMG_0042 2.CR3`), so that the photo never pairs
with another shot's RAW there. ⌘Z and ⇧⌘Z do the same: should another shot's RAW have the name by then, the photo comes
back as `IMG_0042 2.JPG` with `IMG_0042 2.CR3`, and the sidecars that a rating or another app wrote since go along. A
companion that cannot follow (it is locked, say) stays where it is, and the toast says why; an undo or a redo says so
too. Pairs are matched by name at listing time, off the main thread: navigation sees one
entry per pair, and a folder of pairs lists half as many photos.

Right after a photo is opened its folder is still being listed, and its RAW and sidecars are not known yet: for that moment
the Trash, a delete, a move and a copy do nothing, and the toast says to try again. So do a rating, a label and a flag of a
RAW, whose JPEG would take them, and with [`[rating] xmp`](#xmp-ratings) those of any photo, which its RAW's sidecar
takes too. What is about the photo's own file alone goes ahead: sharing it, dragging it out, Reveal in Finder, `exec:`.
The same holds for the photos of a folder, a subfolder included, opened while a move, an undo or a batch is still taking
photos in or out of it, until that is done: a photo goes before its RAW, which may still be on its way. The toast then
says what is running.

Only folder listings pair files. Files opened on their own (several selected in Finder, or dropped together) are each a
photo of their own, without companions: the Trash, a move or a [rename](#rename) takes only that file (a renamed JPEG's
RAW keeps its name, and the toast says so). Open the folder, or one photo of it, to browse its pairs.

With `pair_raw_jpeg = false`, the RAW and the JPEG are two photos again (the set is listed again at once), and a move
takes only the file on screen (and its sidecars).

### Order and wrap

A folder's photos are browsed by name, as Finder sorts them (`IMG_2` before `IMG_10`), unless `[general] sort` (Settings ›
Viewer › Folders) says otherwise: `"modified"` by modification date, oldest first, `"size"` by size, smallest first,
`"captured"` by [capture time](#capture-time-order), and each of them with `-desc` the other way round
(`"modified-desc"`: newest first). Photos of the same date or
size keep their name order, and a descending order is exactly the ascending one reversed. A [RAW+JPEG pair](#rawjpeg-pairs-and-sidecars)
goes by its JPEG's date and size. Changing the order lists the folder again in the background and keeps the photo on
screen; the [picks-only view](#picks), the [filters](#filters), [bursts](#bursts) (photos next to each other in the
new order) and [compare](#compare) follow it. Several folders, or a folder with its [subfolders](#subfolders), keep
their folders in place and order the photos within each, unless a capture-time order
[merges them](#one-timeline-from-several-folders).

#### Capture-time order

`[general] sort = "captured"` (Settings › Viewer › Folders › Sort by: Capture time) browses the photos in the order they
were taken, by `DateTimeOriginal` with its fraction of a second (`SubSecTimeOriginal`): a wedding shot by two
photographers, both cards copied into one folder, plays as one shoot. The order applies within each folder: a folder
opened with its subfolders (`recursive`) or several folders opened together keep their folders where they are, so two
cards in two subfolders (`Wedding/CamA`, `Wedding/CamB`) are merged only with [`merge_folders`](#one-timeline-from-several-folders).
When every photo with a capture time gives its
offset from UTC (`OffsetTimeOriginal`) they are compared in UTC (cameras set to different time zones line up), otherwise
by the cameras' clocks (a body that writes no offset beside one that does, both on the local time). Photos without a
capture time (screenshots, exports without EXIF) come after the others, in name order; `"captured-desc"` is newest
first, with them still last.

The capture times come from the background read of the folder's metadata (the one [bursts](#bursts) use), which starts
after the first photo is on screen: the folder shows in name order at once, and takes the capture-time order once every
photo is read (5,000 RAW files: 10–15 s of idle time; the read pauses while you skim or while a photo decodes). The
folder is then listed again in the background: the photo on screen stays, with every photo decoded around it, and only
its neighbours change. Bursts are made for the new order.

A camera whose clock was off: `shift+o` (`view.sync_clock`, View › Sync Camera Clock) on a photo takes it as the
reference (`Clock reference: Canon EOS R5 #0123…`); `shift+o` again on a photo of another camera taken at the same
moment (the first kiss, the same flash) sets that camera's offset so that the two agree (`Clock of NIKON Z 8 #3456: +1 h
02 min 03 s to match …`), and the order follows at once. A camera is its make, model and serial number when the file
gives one (`BodySerialNumber`), so two such bodies of one model each have their own; bodies of one model that write no
serial number share an offset and cannot be lined up with each other. `shift+o` twice on one photo puts its camera's
clock back as it was. An offset is kept both on the cameras' clocks and in UTC, so it stays right when a photo without
an offset from UTC turns the folder to clock time. Offsets live in memory only: nothing is written to the files or the
config, and they are gone when Peekaboo quits.

#### One timeline from several folders

`[general] merge_folders = true` (Settings › Viewer › Folders › Merge the folders into one timeline when sorted by capture
time) browses a folder with its [subfolders](#subfolders), or several folders and files opened together, as one set
sorted by capture time: opening `Wedding` plays `Wedding/CamA` and `Wedding/CamB` as one shoot, and `shift+o` on a photo
of each lines up their cameras. It applies to `"captured"` and `"captured-desc"` only.

- The photos show folder after folder at once, as without it, and become one timeline once the capture times of all of
  them are read. The merge runs in the background and lists no folder again; the photo on screen stays, with every photo
  decoded around it.
- Photos taken at the same moment go in the order of their folders, then by name. Photos without a capture time come
  after the others, folder after folder, and so does a photo that joins later, until its time is read. One that another
  app saves again keeps its place meanwhile.
- Every photo names its own folder, in the HUD, the title and on its row of the image list (`CamB › IMG_0042.jpg`).
- `opt+down` and `opt+up` go to the nearest photo of another folder, after or before the one on screen: what the other
  photographer took next, or last. At an end a toast says so (`No photo of another folder after this one`).
- A [burst](#bursts) is one camera's, whatever the other cameras took between its photos.
- [Compare](#compare) shows the photo on screen and those after it in the timeline: a pane may show another camera's
  photo. In the burst view it shows the next photos of the burst instead, as in a folder of one camera.
- An undo puts a photo back at its place in the timeline, and a change in one folder lists that folder alone. A
  [RAW+JPEG pair](#rawjpeg-pairs-and-sidecars) is found within its folder, as before. The picks, the filters, compare, the
  slideshow and `wrap` go by the timeline, and [resume](#resume) by the photo.
- A photo [renamed](#rename) keeps its place, and a batch counts `{index}` along the timeline, across the folders. A new
  name counts only where names decide: among photos taken at the same moment, and among those without a capture time.

#### Wrap

With `[general] wrap = true`, → (`nav.next`) on the last photo goes on at the first one and ← (`nav.prev`) on the first
at the last, and a toast says so (`Wrapped to the first image`); in the picks-only view and with a filter, at the ends of
what it keeps. The photos across the end are prefetched like any other neighbour, so the step round shows at once. A
held key stops at the end (press again to go round), and so do the burst view, which keeps within its burst, and a
folder whose subfolders are still listing.

### Resume

For a cull over several sittings: a folder opened again starts at the photo you last looked at in it
(`[view] resume`, on by default; Settings › Viewer › Folders). Once that photo is on screen, a toast says where
(`Resumed at 2341/5000`), and ⌘↑ (`nav.first`) goes to the first image. Opening a file shows that file, as ever, and
leaves its folder's position alone (from Finder to send it to someone, say); browsing on from it is browsing its
folder, so the folder opens later at the photo you left it on. A folder opened with its [subfolders](#subfolders)
remembers a photo of one of them by its path under it (`Ceremony/IMG_0042.jpg`), its own photos by their name; it
finds that photo at its path, or renamed in its folder, and shows it before the folders up to it are listed, and one
that is not there as it was lists nothing for it (the tree's first photo shows at once). Several folders opened
together start at their first image and remember nothing.

The photo on screen is remembered about two seconds after you move to it, at a moment half a second after your last
key (so never during a run of steps), and when the window closes, when you open something else and when you quit.
Peekaboo resumes only at that very photo: the file of its name with its size and date, or the same file renamed. A
photo that is gone or was edited since, a folder renamed or moved, and another folder at the same path (the next
shoot imported into the same folder) open at the first image; the position stays for the folder that was there until
you browse this one. A folder in /Volumes is told apart by its volume too, so two cards a camera names alike
(`/Volumes/EOS_DIGITAL`), mounted in turn, keep their own positions. Up to 100 folders are kept, the one left last
first, in Peekaboo's defaults (`PeekabooResumePositions`), not in this file:
`defaults delete com.thilllon.Peekaboo PeekabooResumePositions` forgets them all. With `resume = false` every folder
opens at its first image and nothing is remembered; positions kept before stay for when it is on again.

File › Open Recent lists the folders and files you opened lately (of several opened together, their folders), as
do the Dock menu and Apple menu › Recent Items. macOS keeps the list; System Settings › Desktop & Dock › Recent
documents, apps, and servers sets how long it is (of many folders opened together, the last ones it keeps).

### RAW at 100 %

Checking focus at 100 % is the step of a cull that repeats most, and a camera RAW takes 0.5–1 s to decode at 45–61 MP.
Some cameras embed a full-size JPEG in the RAW: Nikon NEF, Canon CR3 (its track 1) and Apple ProRAW DNG among them.
At 100 % and beyond (the full resolution), Peekaboo shows that JPEG when the file has one (`[decode] embedded_jpeg`, on
by default; Settings › Performance): a 46 MP Nikon Z7 NEF in 0.13 s instead of 0.58 s for its RAW decode (sharp at
100 % 0.14 s after the key instead of 0.5 s), an iPhone ProRAW DNG in 0.08 s instead of 0.18 s. Whether a file has one
is read from its metadata, without decoding anything: Sony ARW (a 1616 × 1080 JPEG), Fujifilm RAF (4416 × 2944 for
6240 × 4160) and a CR3 shot in HDR PQ (an HEVC rendition, no JPEG) decode their RAW as before.

The camera processed and sharpened its JPEG, which can make focus look better than it is. So at 100 % and beyond the
HUD says which one is on screen, `JPEG` or `RAW` (`IMG_0042.NEF · 12/340 · 8256×5504 · Zoom 100% · JPEG`; while the full
resolution decodes it names the lower tier shown magnified, such as the camera's preview; a RAW smaller than the window
is beyond 100 % at fit already; full mode's `Shown` row names it at every zoom), and `j` (`view.raw`, View › Show RAW
Decode at 100 %) switches the photo on screen to its RAW decode, at any zoom (it decodes the full resolution), and
pressed again back to the JPEG. The picture on screen stays until the other one is decoded, and the photo keeps its
choice while you browse. A RAW without a full-size JPEG shows its RAW decode either way: once Peekaboo knows (a Sony
ARW at once, as no JPEG in it covers even the screen; a Fujifilm RAF once its full resolution is decoded) `j` says so and
decodes nothing. With `embedded_jpeg = false` every RAW shows its RAW decode at 100 % and beyond, and `j` shows the
photo's JPEG.

A [RAW+JPEG pair](#rawjpeg-pairs-and-sidecars) shows its JPEG at every zoom, whatever `embedded_jpeg` says; `j` switches
it to its RAW's decode the same way (the full resolution, at any zoom; `j` again: the JPEG), and the HUD then says `RAW`
at 100 % and beyond. The photo stays the pair: its tags, a move or the Trash are the pair's. Opening the pair's RAW from
Finder sets it to its RAW's decode, which shows once you zoom in (at fit: the camera's JPEG, which the RAW's preview is
too).

With the [vim layer](#vim-layer) on, `j` pans down while zoomed in (and with `defaults = true` goes to the next image):
bind another key for `view.raw` if you use both.

### HDR for one photo

`opt+d` (`view.hdr`, View › Show This Photo in HDR) shows the photo on screen in HDR and leaves every other one in SDR,
which `[decode] hdr = true` would decode in HDR as well. The SDR picture stays until the HDR one is decoded, which takes
about a second for 24 MP, then the HDR one takes its place at the same zoom and pan; at 100 % that is the full
resolution at once. `opt+d` again shows the SDR picture, which is still there (zoomed in since, in full resolution as soon
as that is decoded, which follows the HDR one). So does moving on: the HDR picture is let go of (it takes twice the
memory), and the way back shows the photo in SDR. A photo saved again by another app meanwhile is shown as it is now, in
SDR. With `[decode] hdr = true` the key is the other way round: it shows the photo on screen in SDR.

A photo has HDR to show with a gain map (iPhone, Apple gain-map JPEG and HEIC) or with PQ / HLG pixels (10-bit HEIF from
cameras, HDR AVIF and PNG). Any other says "No HDR in this photo" and decodes nothing: a camera RAW never has it, and of a
[RAW+JPEG pair](#rawjpeg-pairs-and-sidecars) the JPEG may, not the RAW's decode. An animation, [compare](#compare)'s panes,
a photo nothing is decoded of yet and a display that shows no HDR say so too. When the HDR decode fails, at fit or at
100 %, the key says that and the photo is shown in SDR. Full mode's `Shown` row says `HDR` while it is.

### Face zoom

Checking focus in a portrait is looking at the eyes. `shift+f` (`zoom.face`, View › Zoom to Next Face) shows the photo's
first face, left to right, at 100 % in the middle of the window (as far as the photo's edges allow; a face too large
for 100 % at the zoom that shows it twice over, and never below fit), and the toast says which (`Face 1 of 4`). Pressed
again while zoomed in on that photo, it goes on to the next face, and from the last to the first; after fit, or on
another photo, it starts at the first. A photo without a face says `No faces found`. A photo shown whole at 100 % or
more (smaller than the window, under either [fit](#settings)) has no face to zoom in on: it stays as it is, and the
toast says how many faces it has.

Faces are found by Vision on the pixels the viewer already decoded for the screen (the screen tier) of the photo on
screen and the two on each side, in the background: each once the viewer has nothing else to decode, never while you
skim (a search still waiting for a photo you moved on from is dropped), and once per file (a file written again is
searched again). A key pressed before the faces of the photo on screen are found says `Looking for faces…`, looks at
once and zooms when they are (8–15 ms for a screen tier; the first search after launch loads Vision's model, 0.1–0.5 s),
unless you zoom or pan meanwhile. Nothing of it runs at
launch: Vision is loaded at the first search. `[view] face_zoom = false` (Settings › Viewer) looks for no face, and
`shift+f` says so.

### AF point zoom

Checking focus is looking where the camera focused. `shift+a` (`zoom.af_point`, View › Zoom to AF Point) shows the AF
point the camera recorded at 100 % in the middle of the window (as far as the photo's edges allow; an AF area too
large for 100 % at the zoom that shows it twice over), the same place whatever the photo's orientation and your
rotation, and the toast says `AF point`. Where it comes from:

| Camera | Files | What is read |
|---|---|---|
| Canon | CR3, CR2, JPEG | the maker notes' AF points (`AFInfo2`): the points in focus, else those selected, as one area |
| Nikon | NEF, JPEG of the Z 5, Z 6, Z 6II, Z 7, Z 7II, Z 50, Z fc and Z 30 | the maker notes' AF area (`AFInfo2` version 03xx) |
| Sony | ARW, JPEG | the maker notes' `FocusLocation`, with `FocusFrameSize` when the camera wrote it |
| iPhone and other phones | HEIC, JPEG, DNG | EXIF's `SubjectArea` (or `SubjectLocation`) |

A RAW+JPEG pair shown as its JPEG reads the RAW when the JPEG has none. Nikon's DSLRs (which record a point of a grid
that differs by body) and the Z 8, Z 9, Z f, Z 6III, Z 5II and Z 50II (a later layout) are not read yet. A photo whose
camera recorded none (manual focus, another maker, an export without maker notes) says `No AF point recorded`. A photo
shown whole at 100 % or more has nothing to zoom in on: it returns to its fit. A read that takes long (a slow card or
share) says `Reading the AF point…`; pressing again meanwhile waits for the same read.

Nothing is read at launch or while you browse: the first `shift+a` on a photo reads a few KB of the file on a thread of
its own (a CR3: 9.7 KB in 16 reads, 0.02 ms from memory, 0.07 ms from the SSD), and the zoom follows when it lands,
unless you zoom, pan, press another key or move on meanwhile. The answer is kept for the session, per file version.

### Inspection overlays

For checking exposure and focus while culling, four overlays, each turned on and off by its key for the session (View ›
Show Histogram, Show Clipping, Show Focus Peaking, Brighten View; nothing is written):

- **Histogram** (`opt+h`, `view.histogram`): R, G and B (white where all three overlap) and luma in gray, of the image's
  pixels on screen (one of every 4 × 4), in a box at the top right (in a window under 860 points wide, below the toasts).
  The border around the photo is not counted. The tallest bin but the two ends sets the height, so that clipped pixels
  piling up at black or white do not flatten the rest. With an HDR photo shown in HDR (`[decode] hdr`), the box spans
  up to the frame's headroom (8 × SDR white) instead of SDR white.
- **Clipping** (`opt+c`, `view.clipping`): the photo's pixels at the display's white (a channel at 255 of the frame's
  8 bits) red, those at its black (all three at 0) blue. It marks the photo as shown, before the exposure boost: a
  channel an sRGB JPEG clipped at 255 shows in Display P3 below the display's white unless the pixel is white. With an
  HDR photo shown in HDR, white is the frame's headroom (8 × SDR white, what the window asks the display for): a
  highlight above SDR white is not marked unless it reaches it (a display with less headroom clips below it).
- **Focus peaking** (`opt+f`, `view.focus_peaking`): the edges of the frame whose lightness (the luma of its encoded
  values; with an HDR photo in HDR the square root of luminance) steps by 30 % or more from one pixel to the next (a
  Sobel gradient) green: in a detailed landscape at fit
  about a tenth of the pixels, in smooth skin only the sharpest lines. At fit it shows what is sharp at that size; zoom in to judge a detail.
- **Exposure boost** (`opt+e`, `view.exposure_boost`): the photo on screen brighter by `[view] exposure_boost` stops (1
  by default, 0.25 to 4), as an exposure change in linear light: dark venues become readable. The background around it
  stays as it is. It brightens the 8 bits shown, so at several stops the deepest shadows show steps; highlights clip on
  screen; the file never changes.

All four are computed on the GPU from the displayed image (the frame on screen, at its zoom and in its colours), never
from the file, which never changes; in [compare](#compare) each pane has its own. They cost nothing while off: the
frame is drawn as without them, and their shaders are compiled the first time one is turned on, in the background (the
frames before draw without them). While one is on, the frame is drawn into a texture of the window's size (in the screen's
own 8 bits) and then to the screen with the overlays (see docs/DESIGN.md › Inspection overlays for the GPU time).

### Updates

Peekaboo reads the manifest of the latest release on GitHub (`latest.json`, a few hundred bytes) — never
while it launches, and never on the main thread. When a newer release exists, a banner at the bottom of the
window (it waits until you pause, so it never lands between two images) and an item in the Peekaboo menu
offer it:

- With `auto_install = true` the release is downloaded in the background and checked before anything else
  happens: its SHA-256 must match the manifest, and its code signature must be valid and carry Peekaboo's
  identifier (and, for a Developer ID signed app, come from the same team). **Restart to Update** installs it
  now and reopens the image you were looking at; otherwise it is installed when Peekaboo quits.
- With `auto_install = false` the banner says that a release is available; **Update** downloads and checks it
  the same way.

Peekaboo › **Check for Updates…** looks at once, whatever `check` says; so does **Check Now** in Settings ›
Updates, which shows the outcome in its status line (`Up to date (20261125)`). The new bundle replaces the old one
in one atomic rename. When Peekaboo cannot replace itself (it runs from the disk image or from a quarantined
copy, or its folder is not writable), it offers the release page instead. If an install fails when Peekaboo
quits, the next launch says why once, and that release is then offered as a download from the release page
instead of being fetched again; **Check for Updates…** (or a newer release) tries the install again. The exception
is an install that finds that Peekaboo open elsewhere (in another account, say): it replaces nothing and says why,
and the release stays on offer as before, to install at a later quit. A release is named
after its commit, e.g. `20261125-ab2342` (the day and the start of the commit hash); its build number (e.g. `35`)
decides which release is newer. The About panel, Settings (General and
Updates) and `peekaboo --version` show both.

## Key bindings

Bindings live in two tables:

- `[keys]`: the normal context.
- `[keys.zoomed]`: active while the image is zoomed in beyond fit. Keys not bound here fall back to
  `[keys]`. (`[keys.normal]` is accepted as another name for `[keys]`.)

Each entry is `"chord" = "action"` or `"chord" = ["action", "action", …]`; a list runs its actions in
order, so `"shift+3" = ["meta.rate:3", "nav.next"]` rates and advances. It ends at `file.rename` and
`file.export`, in a batch too, when they ask in a sheet: with a template or a recipe it goes on.
`[keymap] defaults` says what the entries go on:

- **`defaults = false`: the file is the whole keymap.** This is the file Peekaboo writes: every default
  binding is a line of `[keys]` or `[keys.zoomed]`, grouped under short headings. Delete a line (or a key
  from its list) to unbind it, change a key to move the binding, add a line for a new one. Nothing comes
  from the code but the [vim layer](#vim-layer) when it is on, which goes on the keys the file leaves free,
  and the default keys of [later versions](#later-versions).
- **`defaults = true`: the built-in keymap, with your entries on top.** Binding a chord the defaults use
  replaces it, and `"none"` removes a binding (`"tab" = "none"`). Files of earlier versions are read this
  way (a file that does not set `defaults`), and so is a file you write from scratch.

In `[keys.zoomed]`, a key that is not bound there falls back to `[keys]`; with `defaults = true`,
`"none"` removes the zoomed binding, so the key falls back.

**One action, several keys.** An entry may also be written the other way round, with the action as the
key and one chord or a list of chords as the value:

```toml
[keys]
"nav.next" = ["n", "ctrl+f"]        # same as "n" = "nav.next" and "ctrl+f" = "nav.next"
"file.trash" = "d d"
"none" = ["tab", "b"]               # unbind both
```

A chord may be bound only once per table, whichever spelling you use.

**Sequences.** A binding may be a sequence of chords separated by spaces: `"g g"`, `"ctrl+x o"`. A key
cannot both be bound and start a sequence: with `z` bound to `zoom.toggle`, `"z z"` is reported as
`"z z" conflicts with "z"`. Unbind the single key first (`"z" = "none"`). There is no timeout, so single
keys never wait.

## Chord syntax

```
binding := chord ( " " chord )*            # "g g" is a sequence
chord   := ( modifier "+" )* key
```

- **Modifiers** (any order, any case): `cmd` / `command` / `super`, `opt` / `option` / `alt`,
  `ctrl` / `control`, `shift`.
- **Keys**: letters `a`–`z`, digits `0`–`9`, the unshifted US-layout symbols `` - = [ ] \ ; ' , . / ` ``,
  and the named keys `left right up down space return tab esc backspace forwarddelete home end pageup
  pagedown f1`…`f20 kp0`…`kp9 kp+ kp- kp* kp/ kp. kpenter`. Aliases: `enter` = `return`,
  `escape` = `esc`, `delete` = `backspace`, `del` = `forwarddelete`, `pgup` / `pgdn`.
- **Swipes, clicks and mouse buttons** are keys too: `swipe_left`, `swipe_right`, `swipe_up`, `swipe_down`, `click`,
  `middle_click`, `mouse4`, `mouse5` ([below](#swipes-clicks-and-mouse-buttons)).
- **Shift is a modifier.** An uppercase letter or a shifted symbol means shift plus the key that
  produces it on a US keyboard: `G` = `shift+g`, `?` = `shift+/`, `+` = `shift+=`, `<` = `shift+,`,
  `>` = `shift+.`, `|` = `shift+\`, `_` = `shift+-`, `!` = `shift+1`, `)` = `shift+0`, `cmd++` = `cmd+shift+=`.
- **Keyboard layouts.** Chords are written in US terms and match keys through your ASCII-capable
  keyboard layout, so bindings keep working while a Korean, Japanese or other input method is active,
  and on German, French and other keyboards:
  - Letters are the keys labelled with them: `z` is the Z key on a German or French keyboard.
  - Digits are the keys that type them, with or without shift: on a French keyboard `1` is the `&` key
    and `shift+1` that key with shift. Where a layout types digits only with option (Lithuanian,
    Vietnamese), the number-row keys are the digits.
  - A symbol is the key that types it: on a German keyboard `+` is the `+` key and `?` is ⇧ß. With
    shift held, the shifted symbol counts.
  - A key that types a letter outside a–z (`ü`, `ß`, `é`, `ñ`, `å`, …) or a symbol of the US number
    row (`$` on a French keyboard, which would otherwise mean `shift+4`) stands for the US key in its
    place: `ü` on a German keyboard is `[`.
  - Option and command do not change the key: `opt+1` is the 1 key rather than `¡`, and on a German
    keyboard `opt+5` is the 5 key (move to slot 5) although it types `[`.

Leave the system shortcuts alone: ⌃Space and ⌘Space (input source, Spotlight), ⌃arrows (Mission
Control), ⌘Tab, ⌘\`, ⌘H, ⌥⌘H, ⌘M, ⇧⌘3/4/5, ⌃⌘Q, ⌥⌘Esc and ⌃1…9 never reach the app or are best kept free.

### Swipes, clicks and mouse buttons

None is bound by default. Name them wherever a key goes, with modifiers, in `[keys.zoomed]` or in a sequence:

```toml
[keys]
"nav.next" = ["right", "down", "space", "pagedown", "swipe_left", "mouse5"]
"nav.prev" = ["left", "up", "shift+space", "backspace", "pageup", "swipe_right", "mouse4"]
"zoom.toggle" = ["z", "middle_click"]
```

- **`swipe_left` … `swipe_down`** are named for the way the fingers go, with natural scrolling or without. A
  **two-finger** swipe (one finger on a Magic Mouse) runs its action once, as soon as the fingers have clearly gone
  one way (30 pt), however far or fast they go on and whatever momentum follows; the next swipe is the next step. It
  is one only while the photo fits the window: zoomed in (before the swipe, or by a key during it), two fingers pan,
  to the photo's edge and no further, and with ⌘ they zoom, so `cmd+swipe_left` takes three fingers. Over the image
  list they scroll the list. A **three-finger** swipe works zoomed in and over the list too, if macOS sends it (System
  Settings › Trackpad › More Gestures › Swipe between pages, set to three fingers, or two or three).
- **`click`** runs as the button comes up, at once: it never waits to see whether a second click follows, so a double
  click runs it twice, and zooms no more (use `z`, or bind `zoom.toggle` to another button). Its second click runs
  only what is bound then: after `"zoom.fit" = "click"` in `[keys.zoomed]`, or `"g click"`, that is nothing. A double
  click without a binding for its first click (other modifiers, or a context without one) still zooms. A press that
  moves more than 3 pt is no click: it pans, moves the window, or drags the photo out (⌥), as without the binding. A
  press that stops a photo gliding after a drag does only that. ⌘-click holds 100 % unless `cmd+click` is bound, and
  `ctrl+click` takes the place of the context menu there (a right-click still opens it). Clicks in the title-bar
  strip, in [compare](#compare) (they select a pane), in the image list, and the one that brings the window forward
  run nothing.
- **`middle_click`, `mouse4`, `mouse5`** (the side buttons, back and forward) run as the button goes down, wherever the
  pointer is in the window.

As with a key, a swipe or a button stops the [slideshow](#slideshow) and does nothing else, and runs nothing while a sheet
(the [print](#print) panel, say) is on the window. Nothing is held with them: a `pan.*` moves one step, and `zoom.hold`
stays until it is run again.

## Actions

Ids are `namespace.verb`, optionally followed by `:argument`.

### Navigation and view

| Id | Does |
|---|---|
| `nav.next`, `nav.prev` | next / previous image |
| `nav.first`, `nav.last` | first / last image |
| `nav.jump:±N` | jump N images, e.g. `nav.jump:+10`, `nav.jump:-10` |
| `nav.next_folder`, `nav.prev_folder` | the first image of the next / previous folder: a [subfolder](#subfolders), or another folder opened with it; in [one timeline](#one-timeline-from-several-folders), the nearest photo of another folder |
| `nav.next_burst`, `nav.prev_burst` | the first photo of the next / previous [burst](#bursts) |
| `zoom.fit`, `zoom.fill` | fit the window (as `[view]` `fit` says) / fill it. `zoom.fit` in the thumbnail grid: all photos in view (below) |
| `zoom.actual` | 100 %: one image pixel per device pixel |
| `zoom.set:<factor>` | absolute zoom, e.g. `zoom.set:2` |
| `zoom.in`, `zoom.out` | one `zoom_step`; in the thumbnail grid: larger and smaller photos (below) |
| `zoom.toggle` | fit ↔ 100 % at the pointer; a photo a shrink-only fit shows at 100 % already: 100 % ↔ the window |
| `zoom.keep` | toggle keeping zoom and pan across images |
| `zoom.hold` | 100 % around the pointer while the key is held; letting go shows the zoom and pan from before (a ⌘-click does the same while the button is down, except in the title-bar strip and in a window without an image, where a ⌘-drag moves the window). Run from a list of actions, where no key is held, it shows 100 % and, run again, goes back; another photo ends it |
| `zoom.face` | 100 % on the photo's first face, left to right; again, on the next ([face zoom](#face-zoom)) |
| `zoom.af_point` | 100 % on the AF point the camera recorded ([AF point zoom](#af-point-zoom)) |
| `pan.left`, `pan.right`, `pan.up`, `pan.down` | pan by 10 % of the window |
| `pan.edge:left`, `pan.edge:right`, `pan.edge:top`, `pan.edge:bottom` | pan to an edge |
| `pan.center` | centre the image |
| `view.fullscreen`, `view.fullscreen_native` | full screen (configured mode / native Space) |
| `view.hud`, `view.hud_hide` | cycle the HUD / hide everything |
| `view.background` | cycle black → gray → checker |
| `view.pixel_grid` | turn the pixel grid (`[view] pixel_grid`: from a zoom of 800 %, not at fit or fill) on or off for the session; nothing is written |
| `view.histogram`, `view.clipping`, `view.focus_peaking`, `view.exposure_boost` | turn an [inspection overlay](#inspection-overlays) on or off for the session: the histogram of the image on screen, its clipped highlights and shadows, focus peaking, the view brighter by `[view] exposure_boost` stops; nothing is written, and the file never changes |
| `view.rotate_cw`, `view.rotate_ccw`, `view.flip_h`, `view.flip_v` | rotate / flip the view (the file is not changed until you [save the rotation](#save-the-rotation)) |
| `view.play_pause` | play or pause an animation (GIF, APNG, WebP, HEIC / AVIF sequence); after its last loop, play again |
| `view.frame_next`, `view.frame_prev` | pause the animation and step one frame (wraps around; hold to keep stepping) |
| `view.picks_only` | browse only the photos flagged Pick, or every photo again (see [picks](#picks)); the [filter](#filters)'s criterion `Picks` |
| `view.filter:<criterion>` | turn a criterion of the [filter](#filters) on or off: `unflagged`, `rejects`, `no_rejects`, `rating:1`…`rating:5` (that many stars or more), `unrated`, `label:<colour>`; `same` filters by the label of the photo on screen (its flag when it has none), and again shows every photo; `none` clears the filter |
| `view.bursts` | turn the [burst view](#bursts) on or off for the session: next, previous, first, last and the jumps stay within the burst on screen |
| `view.image_list` | open or close the image list at the right edge of the window (below) |
| `view.grid` | open the thumbnail grid, a window of its own, or go from it to the viewer and back (below) |
| `view.compare:2`, `view.compare:4` | [compare](#compare) 2 or 4 photos side by side, zoom and pan locked; again (or Esc): one photo; the other count: that many. In the thumbnail grid with two or more [selected](#selecting-in-the-grid): these and no others |
| `view.slideshow` | start the [slideshow](#slideshow) of the photos browsed, from the photo on screen; any key or click stops it |
| `view.sync_clock` | take the photo on screen's capture time as the reference, or, on a photo of another camera, line that camera's clock up with it for the [capture-time order](#capture-time-order); twice on one photo, its camera's clock as it was |
| `view.metadata` | open or close the [metadata window](#metadata-window): every EXIF, IPTC and XMP field of the photo on screen, and a map where it has GPS |
| `view.raw` | show the camera RAW on screen at full resolution from its RAW decode, or from the camera's full-size JPEG again; a RAW+JPEG pair from its RAW's decode, or its JPEG again (see [RAW at 100 %](#raw-at-100-)) |
| `view.hdr` | show the photo on screen in HDR, or in SDR with `[decode] hdr = true`, until you leave it; again, as every photo ([HDR for one photo](#hdr-for-one-photo)) |
| `view.help` | the key cheat sheet |

The **image list** (`view.image_list`, `t`, View › Show Image List) shows every image being browsed at the right edge
of the window, with its thumbnail and name (and its folder's, when several folders are open together or a folder with
its subfolders); picks carry a ⚑, and with a [filter](#filters) on (the picks-only view, say) it lists the photos the
filter keeps. The image on screen is the selected row and stays in view (after a jump past the rows in view, such as
Home or End, the list follows once the image is sharp); a click on a row shows that image. The list scrolls only when
the image on screen changes: files another app adds, removes or renames leave
the rows you scrolled to where they are. Opening it narrows the image area and the image refits (nothing is
decoded again). It is built the first time you open it, and whether it is open is remembered across launches, in
Peekaboo's defaults (`PeekabooImageListOpen`), not in this file. Thumbnails are made in the background, only for the
rows on screen and, once the image on screen is next to their edge, the row on each side (usually ready by the step that
brings it into view), from what the viewer already decoded (the image on screen, its neighbours, previews) or the files'
embedded previews; a file with neither is decoded for its thumbnail only once the viewer has nothing else to decode, and
never while a key is held down. They are let go when the list closes.

The **thumbnail grid** (`view.grid`, `shift+t`, View › Show Thumbnail Grid) shows every photo being browsed in rows of
thumbnails in a window of its own: with its name (and its folder's, as in the image list), its marks (Pick, Reject,
stars, colour labels; a rejected photo is dimmed), a badge for a RAW or a RAW+JPEG pair and, in a [burst](#bursts) of two
photos or more, its number (`3/7`). It is another view of what the viewer browses, not a second place: the photo on
screen has the border, and a step, a mark, a [filter](#filters), another order or a photo that comes or goes shows in both
windows. What you look at stays where it is when the photos around it change: the photo with the border, or the first one
in view when you scrolled away from it.

- The arrows and, with the vim layer, `h` `j` `k` `l` go the way they point, page up and page down by the rows in view.
  Every other key of `nav.next` and `nav.prev` (space, say) goes to the next or the previous photo.
- `zoom.in` (`=`), `zoom.out` (`-`) and a pinch make the photos larger and smaller: cells of 96, 128, 160 (at first), 200, 256,
  320, 400 and 512 points. The photo with the border stays where it is, or the first one in view when that is out of view; with a
  pinch the one under the pointer. The size chosen last is there again the next time.
- `zoom.fit` (`cmd+0`) shows all photos at once, as large as that allows: 40 that are left fill the window. It stays so as photos go
  or come, with another filter and in a window of another size, until a key or a pinch chooses a size, or the grid is closed. More
  photos than fit at 96 points (some 200 in a window of 1728 by 1080 points) have that size, a toast says so, and the page scrolls.
- A click shows the photo in the viewer behind; a double click brings the viewer forward. So do `shift+t` and every
  action about the picture itself: the other zooms, pan, full screen, the overlays, rotation and saving it, [compare](#compare)
  (of the photos selected, if there are two or more), the slideshow.
- A right click, a control click or the menu key opens the [context menu](#share-drag-out-and-the-context-menu).
- Marks, moves, renames, the Trash and everything else act on the photo with the border, as in the viewer, or on the photos
  you [selected](#selecting-in-the-grid). Toasts show in the window in front.
- `esc` lets go of the selection, then closes the grid. In the viewer it goes back to an open grid where it would close the
  window. `cmd+w` closes the window in front, and closing the viewer closes the grid.

The numbers in the bursts go by `[cull] burst_gap` and its keys, and come once the capture times are read, as those of the
[burst view](#bursts) do; until then a photo has none, or the one it had. The names, marks, toasts and the number selected follow
`[hud] font_size` (the names up to twice their size). With VoiceOver the page is a list of the photos in view, each read with its
position, marks and burst and whether it is selected; its cursor goes with the border once you pause, and pressing a photo puts the
border there, while those selected stay so. The grid is built the first time you open it, never at launch, and lets go of its
thumbnails when it closes.

#### Selecting in the grid

Photos selected in the grid have a lighter ground, and how many there are stands at the bottom of the grid and in its title
(`1,240 of 5,000 · 12 selected`). While any are, the keys and menus of the grid mean **all of these and no other photo**: `x`
rejects them, `3` rates them, `cmd+backspace` asks and moves them to the Trash, `m`, `c`, `f2` and `cmd+e` move, copy, rename and
export them, each with one ⌘Z. `e`, `cmd+p` and an `exec:` key take them too, and nothing takes those back. `cmd+c`,
`cmd+opt+c`, `cmd+shift+r`, `cmd+shift+s` and `shift+e` [copy, show in Finder, share and open](#several-photos-at-once) them all,
and so does a drag out of the grid. It is the action's [batch](#batches), `batch.selected:<action>`, which a key can also name.

| What you do | What is selected then |
|---|---|
| click a photo | none; the photo gets the border |
| ⌘-click a photo | it as well, or not any more. The first one takes the photo with the border along, if a click or a key in the grid put it there and you see it |
| ⇧-click a photo | everything from the photo you clicked last (or the one with the border) to it as well; a second ⇧-click goes from the same photo |
| drag from the ground between or beside the photos | what the rectangle touches, alone. The page scrolls on at its edges |
| ⇧-drag, ⌘-drag, from anywhere | what the rectangle touches as well; with ⌘ those that were selected are not any more |
| click the ground | none |
| an arrow, Home, End or another key that goes to a photo | none, unless there is nowhere to go |
| ⇧ and such a key | everything on the way as well. Not where `[keys]` or the built-in keymap has something else for the key with ⇧: `shift+space` goes back |
| `select.all` (`cmd+a`), `select.none` (`cmd+shift+a`), `select.invert` (`cmd+opt+i`) | every photo browsed, none, those that were not |
| `esc` | as before the rectangle while you draw one; else, when no batch runs, none |
| right-click a photo that is not selected | as before: the menu is about that photo alone, which gets the border |
| drag from a photo, which takes it [out to another app](#several-photos-at-once), or all those selected if it is one of them; double-click it, click to bring the window forward | as before |
| a [filter](#filters), a photo moved away, trashed, or saved anew by another app | those that are still there; a toast counts the others, but for those moved or trashed, when they are ten or more |
| an `exec:` that writes to them, a rotation saved | as before |
| another order, a rename, marks | as before |
| closing the grid, opening something else | none |

- **The way back**: `select.again` (`cmd+opt+a`, Edit › Select Again) selects the photos again that were selected before they
  were let go, others took their place, or some left what you browse. When ten or more go at once, or `select.all`, a rectangle
  or a ⇧ too far makes something else of them, a toast says so with the key. Again, it goes one selection further back, and after
  the oldest to the newest; the toast says how many photos come next. It has the last eight selections of ten photos or more,
  as long as the folder is open, a closed grid included; one of fewer photos only while there is none of so many. Of their
  photos it finds those you browse now: turn a filter off first.
- **A photo is the same photo** under the name a rename in Peekaboo gave it, after an `exec:` run on the photos selected wrote to
  it, with its rotation saved, and when ⌘Z brings it back from another disk. When another app writes to it, a command started from
  the viewer, or one that goes on in the background once it has ended, it is not selected any more, and a toast counts them when
  they are ten or more.
- **One photo at a time**: `file.delete`, `file.save_rotation` and `view.sync_clock` are refused while several photos are
  selected, or another one than the one with the border. So is a key whose list does two things to photos. What goes to another
  photo after a mark (`nav.next`, a jump, the next burst or folder) is left out. `view.filter:same` goes by the photo with the
  border.
- `file.open_with:<app>` and `file.open_with_chooser` on more than 20 photos ask first, and so does `file.reveal` on photos in
  more than five folders.
- `shift+s` and `shift+d` put two photos or more that are selected [side by side](#compare), and step through them alone. They
  stay selected.
- `batch.picks:…`, `batch.filtered:…`, `file.trash_rejects` and the other ids that name their photos themselves mean those, and in the viewer
  every key means the photo on screen, whatever is selected in the grid behind it.
- A photo whose file another app has replaced or written to since is left as it is, and the summary names it (`1 failed:
  IMG_0042.jpg was changed or replaced since it was selected: left as it is`). A print takes the file as it is by then. Of a
  [RAW+JPEG pair](#rawjpeg-pairs-and-sidecars) this is so of the JPEG: another RAW under the same name goes unnoticed.
- While a folder is still being listed you can select among its first photos, which stay selected as the rest comes in;
  `select.all` and `select.invert` are refused until all of them are listed.

#### Compare

**Compare** (`view.compare:2`, `shift+s`, and `view.compare:4`, `shift+d`; View › Compare) shows the photo on screen and
the ones after it side by side: two panes (one above the other in a window taller than wide) or four in two rows. It
is for picking the best frame of a burst: the eyes, the expression, the focus.

- The **selected pane** (outlined) is the photo on screen: ratings, labels, flags and every file action apply to it, and
  the HUD's line is its own, at the pane's bottom left. A pane whose photo cannot be opened says why. The arrows (and every other move) move the selection; past the last or the first pane the
  panes move on by one, so ⇧X (reject and next) goes through a burst two or four at a time. A click selects a pane.
- **Zoom and pan are locked**: a zoom key, a pinch, the wheel, a drag or `` ` `` on any pane show the same zoom in every
  pane, with the same point of each picture (relative to its size: the same pixel in photos of the same size) at its
  centre; a pane that comes into view takes it too. Zoomed in beyond what the screen tiers hold, every pane gets its
  photo's full resolution, as many as `[cache]`'s full-resolution share holds together, a camera RAW's full-size JPEG
  first ([RAW at 100 %](#raw-at-100-)). Rotation and flips are each pane's own; the photo on screen keeps its own
  into its pane and back to one photo.
- In the [burst view](#bursts) of folders merged into [one timeline](#one-timeline-from-several-folders) the panes go by
  the burst: they show its photos one after another, whatever other cameras took between them, and past its last one the
  next burst's. A photo in no burst has its own place among the bursts: one without a capture time comes after them all,
  and so does one whose time is not read yet, until it is.
- Again, Esc, or the other key: one photo (the selected one, at the zoom and pan the panes share) or the other count.
- **Only the photos you selected**: pressed in the thumbnail grid with two photos or more
  [selected](#selecting-in-the-grid), both keys compare these and no others. The arrows go from one to the next past the
  hundreds that lie between, as quickly as to a neighbour, and so do Home, End, the jumps, the keys of bursts and folders,
  auto-advance and the slideshow. The photo with the border comes first if it is selected, else the next one after it that is.
  - The HUD's line says which of them the outlined photo is, then its place among all (`IMG_0815.jpg · 3 of 40 selected ·
    815/5000`), and a toast says `Last selected photo` at the end. With fewer photos than panes the last panes stay empty.
  - It stays with the photos it began with when you then take some of them out of the selection, or select none, all, the others
    or those from before. The key pressed in the grid again compares those selected by then. A photo that is moved, trashed or
    left out by a filter is not compared any more, until ⌘Z or the end of the filter brings it back; one that is renamed still is.
  - Esc shows the outlined photo alone, among all of the folder; Esc again goes back to the grid, where the photos are selected
    as before. It is over by itself, and a toast says so, when fewer than two of them are left, or when another photo comes on
    screen: one you click in the image list or in the grid, also with ⌘ or ⇧ to add it to those selected, one you step to in the
    grid, or one that ⌘Z brings back.
  - With one photo selected or none, and pressed in the viewer, the keys compare the photo on screen and those after it.

#### Slideshow

**The slideshow** (`view.slideshow`, `cmd+shift+f`, View › Slideshow) plays whatever is browsed, from the photo on
screen: every photo, or the photos a [filter](#filters) keeps (the picks-only view's 40 picks, for the client), or, in
the [burst view](#bursts), the burst on screen. Every `[slideshow] interval` seconds (3 by default) it goes to the next
photo as → does, without transitions; after the last it starts again at the first (`loop = false`: it stops there,
`Slideshow ended`). Each step is an ordinary step to the next photo, which was decoded ahead while the one before it
showed, so it is sharp at once; with `loop` the first photo is decoded ahead while the last one shows.

- **Shuffle** (`[slideshow] shuffle = true`): the photos browsed in a random order, starting with the photo on screen,
  each once a round; the image list and the HUD's `3/40` follow that order. The browsing set is put in that order in
  place, which keeps every photo decoded; when the show stops, the set is in its own order again, on the photo shown
  last. Folder changes made meanwhile (another app adds or removes a photo) wait until then. Not in the burst view.
  The folder still opens again at the photo shown last (`[view] resume`), never at the photo the shuffle began with.
- **The burst view** plays the burst on screen and starts again at its first photo; a photo that is a burst of its own
  has nothing to play (`Slideshow: only one photo in this burst`).
- **Stopping**: any key, click, scroll or pinch stops it, and does nothing else: a stray key never rates, moves or
  trashes a photo while others watch, a click neither zooms nor pans nor moves the window, and the rest of that
  gesture (a double click's second click, a scroll's momentum) does nothing either; the next key works as usual. The
  menu item again, another menu item (which then runs), closing, minimizing or hiding the window, or opening another
  folder or file stop it too.
- While it plays, the display does not dim or sleep (nobody touches the Mac); it may again once the show stops.

Nothing of it runs while it is off: no timer, no check per step.

#### Metadata window

**The metadata window** (`view.metadata`, `cmd+i`, View › Show Metadata) lists every metadata field of the photo on
screen, as ImageIO reads it: the image's own values (pixel size, depth, colour model, profile, orientation), then EXIF,
EXIF Aux, TIFF, GPS, IPTC and the other dictionaries the file has (the camera's maker notes ImageIO reads, JFIF, PNG,
HEIF…), each sorted by name, then the XMP (the tags ImageIO fills from EXIF and TIFF left out, as those have their
sections), then the XMP sidecar of a camera RAW (`IMG_0001.xmp`: Lightroom's, or the rating, label and flag Peekaboo
writes with [`[rating] xmp`](#xmp-ratings)), every tag of it. A RAW+JPEG pair shows its JPEG's fields and the RAW's
sidecar, not the RAW's own fields. A photo with a GPS position shows it on a map at the top of its GPS section, with a
pin.

- **Sections** collapse and expand with their triangles and stay as you left them, for every photo and across launches,
  in Peekaboo's defaults (`PeekabooMetadataCollapsedSections`), not in this file. A collapsed GPS section makes no map.
- **It follows the photo on screen once browsing pauses** (half a second after the last step), never while you skim or step: the
  file's metadata is read in the background and only the photo you stopped on is shown; a photo saved over by another
  app is read again. The window never takes the keys from the viewer: a right-click on a field copies its value, or its
  name and value. It floats above the viewer, hides when Peekaboo is in the background, and closes with the viewer
  window.
- Nothing of it is built until you first open it, and the map framework (MapKit) is loaded only when a map first shows.

### Files

| Id | Does |
|---|---|
| `file.trash` | move to the Trash, instantly; undo with ⌘Z |
| `file.delete` | delete permanently, after a confirmation; cannot be undone |
| `file.move:<target>`, `file.copy:<target>` | move / copy to a slot, a path, `ask` (picker) or `last` (previous destination); undoable |
| `file.copy_picks:<target>` | copy every photo of the folder flagged Pick to a slot, a path, `ask` or `last` (see [picks](#picks)) |
| `file.copy_filtered:<target>` | copy every photo the [filter](#filters) keeps, in the same way |
| `file.trash_rejects` | move every photo of the folder flagged Reject to the Trash, after a confirmation that says how many (see [picks](#picks)); one undo puts them all back |
| `file.move_rejects:<target>` | move every photo of the folder flagged Reject to a slot, a path, `ask` or `last`; a relative one (`./_rejects`) is a folder next to each photo |
| `file.rename`, `file.rename:<template>` | rename the photo on screen in a sheet, or to what a template makes of it without asking (see [rename](#rename)); undoable |
| `file.save_rotation` | write the rotation and flips on screen into the photo's JPEG without recompressing it (see [save the rotation](#save-the-rotation)); undoable |
| `file.export`, `file.export:<recipe>` | a JPEG or a HEIC of the photo on screen, smaller and without the location if you like: as a sheet asks, or as a recipe says without asking: `file.export:size=2048 to=./Web` (see [export](#export)); undoable |
| `file.print` | the print panel for the photo on screen, on paper or as a PDF (see [print](#print)) |
| `batch.picks:<action>`, `batch.filtered:<action>`, `batch.selected:<action>` | run `file.trash`, `file.move:<target>`, `file.copy:<target>`, `file.open_with:<app>`, `file.rename`, `file.export`, `file.print`, `meta.rate:<n>`, `meta.label:<colour>`, `meta.flag:<flag>` or `exec:<command>` on every pick, every photo the [filter](#filters) keeps or every photo selected in the [thumbnail grid](#selecting-in-the-grid), in the background (see [batches](#batches)) |
| `file.reveal` | show the file in Finder |
| `file.copy_path`, `file.copy_name` | copy the POSIX path / the file name as text, the name [letter for letter](#move-and-copy) |
| `file.copy_image` | copy the file and its image (pasting into Finder pastes the file; image apps get pixels) |
| `file.open_with:<app>` | open with an `[apps]` name, a bundle id, an app name or an app path |
| `file.open_with_chooser` | pick from the apps that can open the file |
| `file.share` | the photo on screen to the macOS share sheet (Mail, Messages, AirDrop, Photos…; see [share](#share-drag-out-and-the-context-menu)) |
| `file.share_picks` | every photo of the folder flagged Pick to the share sheet, in its order |

### Selection

In the [thumbnail grid](#selecting-in-the-grid); with the viewer in front they only say which key opens it.

| Id | Does |
|---|---|
| `select.all`, `select.none` | select every photo browsed / none |
| `select.invert` | select the photos that are not selected, in place of those that are |
| `select.again` | select the photos again that were selected before they were let go; again, those before them |

### Metadata (Finder tags)

| Id | Does |
|---|---|
| `meta.rate:0`…`meta.rate:5` | star rating; 0 clears it |
| `meta.label:<colour>` | `red`, `orange`, `yellow`, `green`, `blue`, `purple`, `gray`, or `none` to clear |
| `meta.flag:pick`, `meta.flag:reject`, `meta.flag:none` | pick / reject flag |
| `meta.auto_advance` | turn [auto-advance](#picks) (`[rating] auto_advance`) on or off for the session; nothing is written, and a badge in the HUD shows while it is on |

### App

| Id | Does |
|---|---|
| `app.undo`, `app.redo` | undo / redo the last file action (trash, move, copy, rename, rating, label, flag, saved rotation; every reject trashed or moved, or the picks copied or renamed, is one step) |
| `app.config` | open the [Settings window](#the-settings-window) |
| `app.config_file` | create the config file if needed and open it in your editor |
| `app.reload_config` | re-read the config file now |
| `app.escape` | stop the [batch](#batches) or the [print](#print) that runs, else close an overlay, else leave full screen, else go back to an open [thumbnail grid](#navigation-and-view), else close the window; with the grid in front, end the rectangle being drawn, else stop the batch, else let go of the [selection](#selecting-in-the-grid), else close the grid |
| `app.close` | close the window (Peekaboo stays running, so the next open is instant) and the [thumbnail grid](#navigation-and-view) with it; with the grid in front, close the grid alone |
| `app.quit`, `app.open` | quit / open files |
| `app.import` | open the [import window](#import), which copies photos from cards into a folder |
| `app.make_default` | make Peekaboo the default app for its image types (only when you run it) |
| `exec:<command>` | run a shell command, see [exec](#exec-commands) |
| `none` | unbind |

## Default keymap

The file Peekaboo writes lists exactly these, in `[keys]` and `[keys.zoomed]` (one line per action,
`"nav.next" = ["right", "down", "space", "pagedown"]`, and one per key of an action list).

| Action | Keys |
|---|---|
| `nav.next` | `right` `down` `space` `pagedown` |
| `nav.prev` | `left` `up` `shift+space` `backspace` `pageup` |
| `nav.first` / `nav.last` | `home` `cmd+up` / `end` `cmd+down` |
| `nav.jump:-10` / `nav.jump:+10` | `[` / `]` |
| `nav.next_folder` / `nav.prev_folder` | `opt+down` / `opt+up` |
| `nav.next_burst` / `nav.prev_burst` | `opt+right` / `opt+left` |
| `zoom.toggle` | `z` (also double-click, unless `click` is bound) |
| `zoom.fit` | `cmd+0` `cmd+9` |
| `zoom.actual` | `cmd+1` |
| `zoom.set:2` / `zoom.set:4` | `cmd+2` / `cmd+4` |
| `zoom.fill` | `cmd+shift+0` |
| `zoom.in` / `zoom.out` | `=` `+` `cmd+=` `cmd+shift+=` / `-` `cmd+-` |
| `zoom.keep` | `shift+z` |
| `view.raw` | `j` |
| `zoom.hold` | `` ` `` (also ⌘-click, held) |
| `zoom.face` | `shift+f` |
| `zoom.af_point` | `shift+a` |
| `view.fullscreen` | `f` `return` `ctrl+cmd+f` |
| `app.escape` | `esc` |
| `view.hud` / `view.hud_hide` | `i` / `tab` |
| `view.background` | `b` |
| `view.image_list` | `t` |
| `view.grid` | `shift+t` |
| `view.pixel_grid` | `'` |
| `view.compare:2` / `view.compare:4` | `shift+s` / `shift+d` |
| `view.slideshow` | `cmd+shift+f` |
| `view.sync_clock` | `shift+o` |
| `view.histogram` / `view.clipping` / `view.focus_peaking` / `view.exposure_boost` | `opt+h` / `opt+c` / `opt+f` / `opt+e` |
| `view.metadata` | `cmd+i` |
| `view.hdr` | `opt+d` |
| `view.rotate_cw` / `view.rotate_ccw` | `r` `cmd+r` `>` / `shift+r` `cmd+l` `<` |
| `view.flip_h` / `view.flip_v` | `\|` / `_` |
| `view.play_pause` / `view.frame_prev` / `view.frame_next` | `k` / `,` / `.` |
| `file.trash` | `cmd+backspace` `forwarddelete` (fn+⌫) |
| `file.trash_rejects` | `cmd+shift+backspace` |
| `app.undo` / `app.redo` | `cmd+z` / `cmd+shift+z` |
| `file.move:ask` / `file.copy:ask` | `m` / `c` |
| `file.move:1`…`9` / `file.copy:1`…`9` | `opt+1`…`opt+9` / `opt+shift+1`…`opt+shift+9` |
| `file.reveal` | `cmd+shift+r` |
| `file.copy_image` / `file.copy_path` | `cmd+c` / `opt+cmd+c` |
| `file.open_with:editor` / `file.open_with_chooser` | `e` / `shift+e` |
| `file.share` | `cmd+shift+s` |
| `file.rename` | `f2` (`fn` + F2, unless the F keys are set to be standard function keys) |
| `file.save_rotation` | `cmd+s` |
| `file.print` | `cmd+p` |
| `file.export` | `cmd+e` |
| `meta.rate:0`…`5` | `0`…`5` |
| `meta.label:red` `yellow` `green` `blue` | `6` `7` `8` `9` |
| `meta.flag:pick` `reject` `none` | `p` `x` `u` |
| the same, then `nav.next` | `shift+` the key: `shift+3` rates 3 and advances, `shift+p` picks and advances (in the [direction of travel](#picks)) |
| `meta.auto_advance` | `a` |
| `view.picks_only` / `file.copy_picks:ask` | `v` / `shift+c` |
| `view.filter:same` | `shift+v` |
| `view.bursts` | `shift+b` |
| `batch.picks:file.rename` | `shift+f2` |
| `batch.picks:file.print` | `cmd+shift+p` |
| `batch.picks:file.export` | `cmd+shift+e` |
| `select.all` / `select.none` / `select.invert` / `select.again` | `cmd+a` / `cmd+shift+a` / `cmd+opt+i` / `cmd+opt+a` ([thumbnail grid](#selecting-in-the-grid)) |
| `app.config` | `cmd+,` |
| `view.help` | `?` `cmd+/` |
| `app.close` | `cmd+w` `q` |
| `app.import` | `cmd+shift+i` |
| `app.quit` / `app.open` | `cmd+q` / `cmd+o` |

On other keyboard layouts the keys are matched as [above](#chord-syntax). A symbol that a layout
types only with option has no default key there, because option keeps the physical key: `]`
(`nav.jump:+10`) and `|` (`view.flip_h`) on German keyboards, `[` and `]` on Spanish ISO ones, `|`
on Swedish, Danish and French ones, `` ` `` (`zoom.hold`; a ⌘-click still holds) on Italian ones. The same goes for the number-row symbols of layouts that type
their digits with shift, since those keys are the digits (`-` on Lithuanian LST 1582). Bind other
keys for them if you use them:

```toml
[keys]
"shift+pageup" = "nav.jump:-10"
"shift+pagedown" = "nav.jump:+10"
"h" = "view.flip_h"
```

**Zoomed** (`[keys.zoomed]`, while zoomed in beyond fit): `left` `right` `up` `down` pan
(`pan.*`), `shift+left` `shift+right` `shift+up` `shift+down` jump to that edge (`pan.edge:*`).
`space`, `backspace` and the page keys keep navigating, so you can pixel-peep a sequence: turn on
`shift+z` (keep zoom), pan with the arrows, advance with space. For a quick look at one spot, hold
`` ` `` (`zoom.hold`) or ⌘-click and hold with the pointer on it: 100 % around the pointer until you let go,
then the zoom and pan from before; a drag meanwhile pans, and a key such as space still moves on.

### Vim layer

`[keymap] vim = true` adds these keys; it stays a switch, never written out in the file:

| Action | Keys |
|---|---|
| `nav.next` / `nav.prev` | `l` `j` `n` / `h` `k` `shift+n` |
| `nav.first` / `nav.last` | `g g` / `G` |
| `zoom.fit` / `zoom.actual` | `w` / `W` |
| `file.trash` | `d d` |
| `file.copy_image` / `file.copy_path` | `y y` / `y p` |
| `pan.center` | `M` |
| zoomed: `pan.left` `pan.down` `pan.up` `pan.right` | `h` `j` `k` `l` |
| zoomed: `pan.edge:left` `bottom` `top` `right` | `H` `J` `K` `L` |

With `defaults = true` the vim layer goes on top of the built-in keymap, so its `k` replaces
`view.play_pause` (and its `j`, `view.raw`); bind another key for that if you use both (`"s" = "view.play_pause"`). In a
file that lists the keymap (`defaults = false`) the vim layer goes under the file's lines: where the file
binds a key, its line wins, so `"view.play_pause" = "k"` keeps `k` (and `"view.raw" = "j"` keeps `j`, in `[keys]`: the
vim layer's `j` still pans down while zoomed in). Delete that line (or move the key,
`"view.play_pause" = "s"`) to give `k` to the previous image, and write `"d d" = "none"` to remove a
key of the vim layer.

## File actions in detail

### Trash and undo

`file.trash` moves the file to the Trash at once (a rename on the same volume) and shows the next image (the previous
one while you browse backwards: the [direction of travel](#picks); so do `file.move` and `file.delete`). A RAW+JPEG
pair's RAW and a photo's `.xmp` sidecars go with it, in the background ([pairs](#rawjpeg-pairs-and-sidecars)).
⌘Z puts it back where it was, for the whole session. Finder's "Put Back" may not know about files
trashed by apps, so use ⌘Z. A volume without a Trash reports an error; nothing is deleted silently.
macOS sometimes refuses the Trash of an exFAT or FAT32 card for as long as the card stays in: Peekaboo then moves the
file into it itself, without the note that Finder's "Put Back" goes by; ⌘Z works as ever.
If the Trash was emptied meanwhile, undo says so (`IMG_0042.jpg is no longer in the Trash`), and
the next ⌘Z goes on to the change before it; so it does after undoing a copy on a volume without a Trash, which
leaves the copy as it is (`Cannot move the copy IMG_0042.jpg to the Trash (its volume has none): left as it is`). An
action on many files ([every reject](#picks), copying the picks, a [batch](#batches)'s trash, move, copy or rename) is
one step of undo: ⌘Z puts all of its files back in the background, each with these checks, and names the ones it could
not put back; those that may still come back (a read-only folder, a card that is out) stay for the next ⌘Z.

### Move and copy

A target is either a slot name from `[slots]` or a path. Paths may start with `~`; a relative path
(`./_keep`, `../Selects`, or a slot such as `3 = "./_rejects"`) is resolved against **the folder of the
current image**, so it means "a subfolder next to this photo". `.` and `..` are resolved before use.
A folder opened with its [subfolders](#subfolders) leaves these folders out, so a photo moved there leaves the set.
Missing folders are created. A file never overwrites another one: a name that is taken (even by a
broken symbolic link) becomes `name 2.jpg`, `name 3.jpg`, … (like Finder's Keep Both), decided by an
exclusive rename, so a file that appears at the last moment is not replaced either. Undo moves the file
back (or removes the copy). Copies, and moves to another volume, run in the background: the next image
shows at once, and a failure brings the file back. So do their undo and redo; another ⌘Z or ⇧⌘Z does
nothing until the one in progress has finished, and the toast says so.

While photos are on their way:

- **⌘Z takes back the last thing you did**, also while a photo is still being copied, moved to another volume or trashed
  with its RAW: what you did since goes first, at once. Then ⌘Z waits for that photo, and the toast says so (`Undo waits ·
  still copying IMG_0042.JPG to Selects`), and takes it back when it is there. Should the copy fail, that ⌘Z does nothing,
  nor do those behind it; one for a newer change still goes ahead. When a ⌘Z or ⇧⌘Z itself fails, all that wait behind it
  are dropped. Another file action meanwhile drops a ⌘Z that waits, and so does opening another folder; the toast says so
  (`the undo that waited is dropped`). Quitting drops it too. A batch refuses ⌘Z and ⇧⌘Z while it runs.
- **Nothing waits for ever**: when the photo is still on its way after a minute (a network share went away), ⌘Z gives up
  and says so (`Still copying IMG_0042.JPG to NAS · ⌘Z again undoes the change before it`). From then on ⌘Z goes past it, to
  the changes before it that are not about that photo, whatever it was called and wherever it was then; those stay, and can
  be undone once the copy has ended. The folder does not wait for the copy any more either: it is listed with what is there,
  and again when the copy ends. It is the same with a batch, an undo or a redo that has not got on for a minute: ⌘Z says so,
  and the next one goes past it. Not with a rename. What ends after all is undone in its turn; a ⌘Z that waits meanwhile
  still goes past it. A ⇧⌘Z of something about a photo that was left behind so does nothing until that has ended, and the
  toast says what runs (`Still undoing the last change: wait for it to finish`).
- **A photo that is being copied keeps its files**: the Trash, a delete, a move and a rename of it are refused until it is
  copied (`Still copying IMG_0042.JPG to Selects: wait for it to finish`), of a batch for the photos it has yet to do. The
  same goes for a photo that ⌘Z or ⇧⌘Z puts back, moves or copies in the background. A photo that is being moved, trashed or
  put back, or whose copy still gets its RAW, is not copied, rated, labelled or flagged there either, when the folder is listed
  meanwhile: it may be there without its RAW. One that waits for its new name, or for its old one back, is. Other photos do
  not wait, except for a rename: it waits for any photo that is on its way with its RAW or a sidecar, and for a batch, an undo
  and a redo.
- **No copy starts in a folder that is losing files**: while ⌘Z, ⇧⌘Z, a move, a rename or the Trash (of a photo with its RAW,
  or of many) still changes files there, a copy into it is refused, and the toast says what runs. It would take a RAW that
  goes a moment later for one that is there already.
- When another app took the RAW or a sidecar that a copy was to take along, the toast names it: `Copied to Selects without
  IMG_0042.CR3`.

Safety rules:

- A symbolic link is moved, copied or trashed as the link; its target is never touched.
- A file keeps its name letter for letter, also where a letter can be stored in two ways (`é` as one character, as
  Windows and the web write it, or as `e` and an accent; `한` whole or in its parts), also with ⌘Z and ⇧⌘Z. A [new
  name](#rename) is stored as it is typed. Some disks have one way for all names: HFS+ stores the second. exFAT and FAT
  cards store the first, but macOS reports their names in the second, so a photo from a card reaches the Mac with that.
  On such a card Peekaboo names files the way macOS reports them, so that Finder and other apps can rename and delete
  them at once. A name too long that way (more than 84 Hangul syllables of three letters before `.jpg`) is refused there, and
  the photo stays where it is.
  A folder that a move or a copy makes has the letters typed in config.toml, its missing parents too, and one that ⌘Z or
  ⇧⌘Z makes anew has those it had. One that is there already is found by either way, and keeps its own.
- A move to another volume copies first and removes the original only once the copy is complete. If
  the original cannot be removed (a read-only folder or card), the copy is removed again and the toast
  suggests copying instead.
- That move removes the original only if it is still the file that was copied. If another app saved
  a new version over it meanwhile (or renamed or removed it), the move ends as a copy and the original
  is left as it is (`IMG_0042.jpg changed during the move: copied to Card, original left as it is`).
  If the file was written to during the copy, the copy may be torn: it is removed again and nothing
  moves. Undo and redo of a move across volumes follow the same rule.
- A copy holds the whole photo, Finder tags included, also when another app trashes, moves, renames or deletes that
  while its RAW still waits to be copied to a card. A file that another app writes to while it is copied is not copied
  (`Cannot copy IMG_0042.CR3: it changed while it was being copied`): copy it again.
- Undo and redo leave a file alone if it was replaced or edited since the action (`IMG_0042.jpg was replaced or edited
  since it was copied: left as it is`). Renames and tag changes do not count as edits. (An `.xmp` sidecar that was
  edited still goes along with its photo when a move is undone or redone, but the undo of a copy leaves it.) A change
  that can never be undone (its file was replaced, edited or removed) is dropped after that message, so the next ⌘Z
  undoes the change before it. A failure that may pass, such as a read-only folder, keeps the change for another try.
- A card that is out keeps the change too, of whatever kind it is: `IMG_0042.jpg: the disk EOS_DIGITAL is not connected`.
  Put it in again and press ⌘Z again. When it is pulled while a photo and its RAW are put back, what is not back yet
  waits for that ⌘Z, and one ⇧⌘Z then takes the photo whole again. (A redo that is cut short leaves the RAW where it is,
  as a first move does, and ⌘Z puts the photo back beside it.) Another card of the same name in its place is left alone
  (`the disk EOS_DIGITAL that is connected is another one`), whatever photos are on it. (This is for what is mounted in
  `/Volumes`, at any depth. Disks are told apart by their UUID: a network share may have none.)
- A folder that was deleted meanwhile keeps nothing: ⌘Z makes it anew for the photos that go back into it, and what was in
  it is gone (`IMG_0042.jpg is no longer in Selects`), so the next ⌘Z undoes the change before.
- A read-only source or destination folder fails with a message such as `Cannot move IMG_0042.jpg:
  Permission denied`; nothing is moved or recorded. Messages name files and folders, not full paths.
- A file locked in Finder (Get Info › Locked) is copied with its lock, and cannot be moved, on the same
  volume or across volumes (`Cannot move IMG_0042.jpg: Operation not permitted (it is locked)`).
  Undoing a copy of it unlocks the copy to put it in the Trash.

`file.move:ask` (`m`) and `file.copy:ask` (`c`) open a menu of your slots. A slot whose name is one
character (`1`…`9`, `k`, …) is chosen with that key. Return picks the previous destination, and `o`
("Other Folder…") chooses any folder. `file.move:last` repeats the previous destination without asking.
Undoing a copy moves the copy to the Trash, as Finder does. Where there is no Trash (some network
shares), undo says so and leaves the copy alone; it never deletes the copy instead.

### Ratings, labels and flags

They are stored as Finder tags, so they show in Finder, survive copies and are searchable in Spotlight
(`tag:★★★`):

- **Rating**: one tag spelled with N `[rating] star` characters (`★★★` for 3). Setting a rating
  replaces the previous one; 0 removes it.
- **Label**: Finder's colour label. The tag uses the colour's name in your system language, so it is
  the same tag Finder's own colour menu sets. A colour means what you make it mean (yellow for "decide later",
  say); the [filter](#filters) counts a file's colours as Finder shows them: those of a tag you gave a colour too, and
  a label another app or an older Mac set without a tag.
- **Flag**: the tags `Pick` or `Reject`, never both.

Other tags on the file are kept. Every change can be undone. Lightroom, Bridge and Photo Mechanic read
XMP rather than Finder tags: see [XMP ratings](#xmp-ratings).

### XMP ratings

With `[rating] xmp = true` (Settings › Files › Ratings, off by default), Peekaboo also works with the ratings
Lightroom, Capture One and Bridge read:

- **Reading.** A photo without a Finder tag rating takes its own: the `xmp:Rating` of a camera RAW's sidecar
  (`IMG_0001.xmp` next to `IMG_0001.CR3`), else the rating the camera or an editor stored in the file. It counts in
  the [counter](#picks), matches the [filter](#filters) and shows in the HUD as `★★★★ XMP` (sidecar) or
  `★★★★ in file`. A Finder tag's rating wins. Sidecars are read with the folder's tags (one file open per RAW), the
  ratings in the files by the background metadata sweep, so they appear over the first seconds of a large folder. A
  sidecar another app changes while the folder is open is read again when its photo changes or the folder is opened
  again.
- **Writing.** A rating, label or flag set on a camera RAW (not DNG), or on a [RAW+JPEG pair](#rawjpeg-pairs-and-sidecars)
  (its RAW's sidecar, `IMG_0001.xmp`), also goes to its sidecar, made if there is none: `xmp:Rating` (0 for none, as
  Lightroom writes it), `xmp:Label` (the colour's English name) and the flag as `xmpDM:pick` (`1` pick, `-1` reject;
  Lightroom Classic 13.2 and later). A sidecar Peekaboo makes always holds a rating, the RAW's own when you set a label
  or a flag (0 when the camera stored none), since Lightroom and Capture One read the sidecar instead of the RAW. Undo
  puts back what the sidecar held before (Lightroom's rating, label or flag), and redo writes the change again.
  Everything else in the sidecar (develop settings, keywords) stays; one Peekaboo cannot read is left alone, and a
  toast says so. The writes run in the background and never list the folder again (but for marks on
  [many photos](#batches), once at their end); a sidecar Peekaboo makes moves,
  copies and goes to the Trash with its photo from then on, and a quit waits for the writes still running.
- **Labels.** Finder's seven colours are written by their English names: `Red`, `Yellow`, `Green`, `Blue`, `Purple`,
  `Gray` and `Orange`. Lightroom's default label set (Red, Yellow, Green, Blue, Purple) has no Gray and no Orange, so
  Lightroom shows those two as a custom (white) label.
- **Originals are never rewritten**: a JPEG, HEIC or DNG keeps its rating in the file, which Peekaboo shows but
  does not change; clearing its Finder tag rating shows the file's own again.

### Picks

For culling a large shoot: pick with `p` (or `shift+p`, which picks and advances), then work with the picks
alone. There is no database: a pick is the Finder tag `Pick` on the file. Peekaboo reads the folder's tags once,
in the background after the first image is on screen (about 40 ms for 5,000 photos), and keeps them current as
you mark. When the folder changes, it reads only the files that are new, changed (another app saved them anew,
which can drop their tags) or back (moved out and put back). With several folders open together (dropped or chosen
together), or a folder with its [subfolders](#subfolders), the picks are those of every folder: the counter, the
picks-only view and copying the picks work across them, in the order they browse, and a name two folders share is
copied under a number.

- **Counter.** The HUD counts the photos rated `[cull] min_rating` stars or more (3 by default), the rejects and the
  picks: `IMG_0042.jpg · 42/5000 · ★3+ 112 · ✗ 4210 · Picks 37 · …`, each count while there is one. With a `[cull]
  target`, the picks count against it from the start (`Picks 0/40`, `Picks 37/40`), and the toast of the action that
  brings the picks to the target says so: `Pick · Target reached: 40 picks` for the 40th pick, and the same when you
  un-pick, reject or move picks down to 40. The counts show once the folder's tags are read (the same read as the
  picks: no other file access), and follow every mark, undo and move at once.
- **Picks-only view** (`view.picks_only`, `v`, View › Filter › Picks). Only the picks, in the folder's
  order: next, previous, first, last, jumps and prefetching work within them, and the HUD counts within them
  (`Picks 12/37`, then the target on its own: `Target 40`). The photo on screen never changes when you switch the
  view on or off, and the photos decoded before it began stay in the cache while it is on, as far as the cache's budget
  and free memory allow: a view that ends on the photo it began on shows the next photo at once. A photo on screen that
  is not a pick (you un-picked it, or the view began on it) stays until you move on, shown as `Not a pick · Picks 36`:
  → then goes to the next pick after it, ← to the one before. When no pick is left, the next move goes on among every
  photo. With no picks, the view does not start.
- **Copy all picks** (`file.copy_picks:<target>`, `shift+c` for `ask`, File › Copy All Picks to…). Copies
  every pick of the folder, in its order, to a slot, a path, the last destination (`last`) or a folder you
  choose (`ask`, the same picker as `file.copy:ask`). It reads the tags again first, so picks changed in Finder
  meanwhile count, and runs in the background (yielding to the viewer on a slow disk) with a progress toast and
  a summary. It never replaces a file: a name that is taken gets a number (`IMG_0042 2.jpg`), and a pick the
  folder already holds is skipped (a copy made earlier: the same name, size and date; on a disk that keeps dates
  less precisely, such as a FAT or exFAT card, an HFS+ disk or a network share, also the same first and last
  64 KB), so copying again after picking more adds only the new picks. Copies keep their tags. One ⌘Z puts every copy
  it made in the Trash (each only while it is the copy it made), and ⇧⌘Z copies them again.
- **Marks for all of them** (`batch.picks:meta.rate:4`, `batch.picks:meta.label:red`, `batch.picks:meta.flag:none`; no key
  is bound to them): every pick rated, labelled or unflagged at once, with one undo (see [batches](#batches)).
- **Every reject at once** (`file.trash_rejects`, `cmd+shift+backspace`, File › Move All Rejects to Trash…; and
  `file.move_rejects:<target>`, File › Move All Rejects to…). The first asks, naming how many (`Move 4210 rejects to the
  Trash?`), then moves every photo of the folder flagged Reject to the Trash; the second moves them to a slot, a path,
  the last destination or a folder you choose (`ask`), without asking, and a relative target (`./_rejects`, also as a
  slot chosen in the `ask` picker) is a folder next to each photo, as moving that photo alone would make it (in a folder
  with its [subfolders](#subfolders), each folder's rejects go to its own `_rejects`, which the set leaves out). The
  rejects leave the browsing set at once, the photo on screen giving way to the next one in the
  [direction of travel](#picks); their files go in the background, with a progress toast and a summary (`Moved 4210
  rejects to the Trash · ⌘Z`), each only while it is still flagged Reject: a photo that another app unflagged meanwhile
  stays where it is and comes back into the set, and so does one that cannot move (locked, say), named in the summary.
  The rejects are those Peekaboo knows (the folder's read and every mark since): a Reject set in Finder on a photo that
  is already listed counts after the next read, as for the picks. One ⌘Z puts them all back, ⇧⌘Z does it again;
  meanwhile another ⌘Z, or another batch, waits for the one that runs. You can go on culling while the files go: a
  photo trashed or flagged meanwhile came after the batch, so ⌘Z undoes that first. With the Rejects filter on, the
  filtered set ends with them: every photo again.
- **Auto-advance** (`meta.auto_advance`, `a`, Edit › Auto-Advance After Marking) turns `[rating] auto_advance` on or
  off for the session: plain `0`–`9`, `p`, `x` and `u` then also go on to the next photo, or no longer do, on the keys
  the setting would change (not the keys of a file that only overrides the built-in keymap, nor a list of yours that
  ends in `nav.next`: those stay as written either way). While it is on, a badge at the right end of the HUD line says
  so, with the direction it goes on in: `Auto-advance →`, or `Auto-advance ←` while you browse backwards. Nothing is
  written to this file (the key flips a flag the key presses check), so the setting is what each session starts with;
  changing it in the file or in Settings applies again.
- **Direction of travel.** After a move, a trash or a delete takes the photo on screen away, and after marking and
  going on (`shift+` a culling key, or a plain one with auto-advance), the photo shown next is the neighbour in the
  direction you were browsing: the previous one while you go backwards (after ← or ↑, End, or a jump back with `[`),
  else the next one (after → or ↓, Home, or a jump ahead with `]`). At an end of the set it is the other neighbour, and
  the direction stays. In the burst view of [one timeline](#one-timeline-from-several-folders) it is the neighbour in the
  burst, and past the burst's end (or its beginning) the first photo of the next (or previous) burst, not what another
  camera took in between. A change of the set itself is no step: after an undo brings a photo back, or a move empties the
  picks-only view, you go on the way you went. Either neighbour is prefetched, so it is on screen at once. A key of
  your own that runs another action and then `nav.next` (`"k" = ["file.copy:3", "nav.next"]`) goes to the next image
  as written.

A tag changed in Finder on a photo that is already listed raises no folder event: the counter and the view show it
after the next copy of the picks (which reads every tag again) or when the folder is opened again. A FAT card
stores local times, so after a change of time zone or daylight saving time its dates are an hour off and copying
again there makes numbered copies.

`[rating] storage = "none"` turns picks and the cull counter off with the ratings, labels and flags: no tags are read.

### Filters

A pass of a cull walks only the photos still in play. The filter keeps the photos that meet each of its criteria
(an AND), from the same tag read as the picks:

- **Flag**: the picks (`v`, the picks-only view), the unflagged photos, the rejects, or every photo but the rejects
  (Hide Rejects); one at a time.
- **Rating**: that many stars or more (`★3+`), or unrated; one at a time.
- **Label**: one colour or more (a photo with any of them): Red, Orange, Yellow, Green, Blue, Purple, Gray.

View › Filter lists every criterion, the ones that are on checked, and Clear Filter; each item turns its criterion on
or off (`view.filter:<criterion>`, see [actions](#navigation-and-view)). **`shift+v`** (`view.filter:same`) shows the
photos with the label of the photo on screen, or with its flag when it has no label (on a pick: the picks-only view),
and pressed again, every photo. Nothing about a colour or a flag is special: the filter is the same for all of them.

It works as the picks-only view does, which is the filter `Picks`: next, previous, first, last, jumps and prefetching
go through the photos it keeps, in the folder's order (across every folder open together), and the HUD names it and
counts within it: `IMG_0042.jpg · Yellow 12/120 · …` (the picks-only view: `Picks 12/37`), and a toast when it starts,
`Filter: Yellow · 120`. The image list lists only those photos. The photo on screen never changes when the filter
starts, changes or ends: one it does not keep (its marks changed there, or the filter began on it) stays, shown as
`Filtered out · … · Yellow 119`, until you move on, and then leaves the filtered set; undo brings it back. The photos
decoded before the filter started stay in the cache while it is on, as in the picks-only view: a filter that ends on
the photo it started on shows the next photo at once. A filter that keeps no photo does not start
(`No photos match Blue`), and when the last photo it kept goes, the next move goes on among every photo.

File › Copy Filtered Photos to… (`file.copy_filtered:<target>`) copies the photos the filter keeps, as copying the
picks does: in their order, never replacing a file, reading the tags again first.

The filter is evaluated from the marks Peekaboo reads once per listing, off the main thread (no other file access):
starting or ending it on 5,000 photos costs the main thread about what the picks-only view does, and a navigation adds
one lookup for the photo it leaves, which, when it no longer matches, leaves the filtered set in place, without a new
set. It is not remembered: the folder opens again on the photo it was left on, among every photo.

### Bursts

A burst is a run of photos next to each other in the browsing set that one camera took close together: each at most
`[cull] burst_gap` seconds (2 by default) after the one before it, by `DateTimeOriginal` with its fraction of a second
(`SubSecTimeOriginal`), compared in UTC when both photos give their offset (`OffsetTimeOriginal`), else on the camera's
clock. Another camera (another make, model or serial number) starts a burst of its own, and so does a photo without a
capture time (a screenshot, an export without EXIF) belongs to no burst. Bursts follow the order you browse in, so a shoot of one camera,
named in its order, groups as it was taken; with a [filter](#filters) on, they are bursts of the photos it keeps. In folders
merged into [one timeline](#one-timeline-from-several-folders), a burst is what one camera took close together also when
another camera's photos lie between: the burst view steps over those, and the next burst is the one that starts next.

- **Between bursts**: `opt+right` (`nav.next_burst`, Go › Next Burst) goes to the first photo of the next burst,
  `opt+left` (`nav.prev_burst`) to the first photo of the one before; at an end a toast says `Last burst` or
  `First burst`.
- **Within a burst**: `shift+b` (`view.bursts`, View › Browse Within Bursts) turns the burst view on and off for the
  session. While it is on, next, previous, first, last and the jumps stay within the burst on screen (a step past its
  end stays there, with a toast naming the key that goes on: `Last in burst · ⌥→: next burst`), and the HUD says
  where in it the photo is: `IMG_0042.jpg · 42/5000 · Burst 3/7 · …` (`No capture time` on a photo in no burst, whose
  steps go where they would without the view, in one timeline of several folders to the photo next to it burst after
  burst). The browsing set does not change: every photo decoded stays.

Once a burst key or the burst view has been used, the first photos of the next and previous burst are decoded ahead,
after the photos around the one on screen and only while nothing else decodes, so `opt+right` and `opt+left` show them
sharp at once from anywhere in a burst.

The capture times come from the background read of the whole folder's metadata that starts after the first image is
on screen (5,000 RAW files take 10–15 s; the photo on screen and the ones after it first, and every photo already
decoded is known): a photo whose time is not read yet is in no burst, shown as `Burst …`, until it is, and the
bursts follow as the read goes on. Until then the burst view lets next and previous through such a photo, and Home,
End and the jumps stop at the burst's end known so far (`Last in burst so far (reading capture times…)`); at the last
burst read so far the burst keys say `Last burst so far` (`First burst so far` going back: a folder opened again starts
the read at the photo it was left on). Nothing is grouped until a burst key or the burst view first asks for it; then the
grouping runs off the main thread (a walk of the set, one lookup per photo) whenever the set or the capture times change.

### exec commands

`exec:<command>` runs the command with `/bin/sh -c`, in the background; its output is discarded and a
toast reports a non-zero exit status. The file's values are passed in the command's **environment**,
never pasted into the command text, so no file name can run code (a photo named `$(rm -rf ~).jpg` is
just a name). The command gets the name [letter for letter](#move-and-copy), as the folder has it, and its own text as you
wrote it, so what it makes from `{stem}` is spelled like the photo. Each placeholder becomes a reference to its variable:

| Placeholder | Variable | Example for `/Photos/Trip/IMG_0042.HEIC`, 42nd of 120 |
|---|---|---|
| `{path}` | `PEEKABOO_PATH` | `/Photos/Trip/IMG_0042.HEIC` |
| `{dir}` | `PEEKABOO_DIR` | `/Photos/Trip` |
| `{name}` | `PEEKABOO_NAME` | `IMG_0042.HEIC` |
| `{stem}` | `PEEKABOO_STEM` | `IMG_0042` |
| `{ext}` | `PEEKABOO_EXT` | `HEIC` |
| `{index}` | `PEEKABOO_INDEX` | `42` (1-based) |
| `{count}` | `PEEKABOO_COUNT` | `120` |

Quoting rules: the reference is quoted for where the placeholder stands, so every value stays exactly
one word, spaces and quotes included. You can write placeholders bare or inside quotes:

| You write | The shell runs |
|---|---|
| `open -R {path}` | `open -R "${PEEKABOO_PATH}"` |
| `echo "x {path}"` | `echo "x ${PEEKABOO_PATH}"` |
| `echo 'x {path}'` | `echo 'x '"${PEEKABOO_PATH}"''` |
| `cp {path} ~/Desktop/{name}` | `cp "${PEEKABOO_PATH}" ~/Desktop/"${PEEKABOO_NAME}"` |
| `echo "$(basename {path})"` | `echo "$(basename "${PEEKABOO_PATH}")"` |
| `printf %s $'{name}\n'` | `printf %s $''"${PEEKABOO_NAME}"$'\n'` |
| `echo $(({index} + 1))` | `echo $((${PEEKABOO_INDEX} + 1))` |

Inside `$((…))` quotes are a syntax error, so `{index}` and `{count}` (digits only) stand bare there;
the other placeholders stay quoted and the shell refuses them, rather than evaluate a file name as
arithmetic. `\{path}` and `${path}` are left as they are, and so is anything after a `#` comment. You can also use
the variables directly (`"$PEEKABOO_PATH"`); quote them yourself then. `{name}`, `{stem}` and `{ext}`
may start with `-`, so put `--` before them for commands that would read them as options; `{path}` and
`{dir}` always start with `/`. Do not pass placeholders to `eval` or `sh -c`, which would parse the
value as code again.

A command gets the name its photo has when it starts. One that opens the file later goes by that name, which another
photo may have by then: after an undo of a [rename](#rename), say.

### Batches

`batch.picks:<action>` runs one action on every photo of the folder flagged Pick, `batch.filtered:<action>` on every photo
the [filter](#filters) keeps, `batch.selected:<action>` on every photo selected in the [thumbnail grid](#selecting-in-the-grid)
(as the action's own key does there), in the folder's order, in the background, with a progress toast and a summary. The
action is one of these, written as on its own:

| Action | On every photo |
|---|---|
| `file.trash` | to the Trash, after a confirmation that says how many (`Move 37 picks to the Trash?`) |
| `file.move:<target>` | to a slot, a path, `ask` or `last`; a relative one (`./_out`) is a folder next to each photo |
| `file.copy:<target>` | the same as `file.copy_picks` / `file.copy_filtered`: never replacing a file, skipping copies made before |
| `file.open_with:<app>` | in one app, all at once |
| `file.share`, `file.reveal`, `file.copy_image`, `file.copy_path`, `file.copy_name`, `file.open_with_chooser` | `batch.selected:` alone: [given to other apps](#several-photos-at-once), without a change to any file |
| `file.rename`, `file.rename:<template>` | one [rename](#rename) template for every photo, asked for in a sheet or given: `{index}` and `{count}` count among the photos of the batch |
| `file.export`, `file.export:<recipe>` | a JPEG or a HEIC of it, as an [export](#export) of one photo makes, asked for in a sheet or given: `{index}` and `{count}` count among the photos of the batch |
| `file.print` | one print, on contact sheets or a photo a page, on paper or as a PDF (see [print](#print)) |
| `meta.rate:<n>`, `meta.label:<colour>`, `meta.flag:<flag>` | the [rating, label or flag](#ratings-labels-and-flags), without asking; `0` and `none` clear it |
| `exec:<command>` | the command, once per photo, one after another: `{index}` and `{count}` count among the photos of the batch |

```toml
[keys]
"ctrl+x shift+m" = "batch.picks:file.export:size=2048 to=~/Desktop/For Anna name={index:3}_{stem}"
"ctrl+x shift+o" = "batch.filtered:file.open_with:preview"
"ctrl+x shift+k" = "batch.picks:file.move:./_keep"
"ctrl+x 4" = "batch.picks:meta.rate:4"            # every pick gets four stars
"ctrl+x r" = "batch.filtered:meta.label:red"      # every photo of the filter gets the label Red
"ctrl+x u" = "batch.filtered:meta.flag:none"      # and these are picks, or rejects, no more
```

- **In the background**: the files go on a utility queue, and a command runs at utility QoS (it and what it starts), so
  on a slow disk their reads yield to the viewer's decodes; you can go on browsing meanwhile. A trash or a move takes
  the photos out of the browsing set at once and is one step of undo (⌘Z puts them all back), as for
  [every reject](#picks); a copy, a rename, exports and marks are one step too. A command's work cannot be undone.
- **Esc stops it** before its next photo (`Stopping…`); a command that runs is terminated (SIGTERM to it and what it
  started), so a hung or hour-long one stops too. What it did stays done (and undoable), and the summary says how many it
  left (`Ran sips … on 12 of 40 picks · stopped: 28 not run`). Until the batch has ended, Esc only stops it, however
  often it is pressed; once nothing runs, Esc is Esc again.
- **Marks for many photos** (`meta.…`) are what the action sets on one: a rating replaces the rating, Reject replaces
  Pick, and every other tag stays. The summary says how many got them, how many had them and what failed (`★★★★ on 35 of
  38 picks · 2 had it already · 1 failed: Cannot tag IMG_0042.jpg: Permission denied · ⌘Z`): a photo whose tags cannot be
  read or written keeps those it has. The counter, the [filter](#filters) and the grid's tiles follow all at once when the
  batch ends; a photo you go to meanwhile shows what its file says by then. A filter that keeps no photo any more ends, and
  the summary says so (`Flag cleared on 38 picks · ⌘Z · no picks left`). ⌘Z gives every photo back the tags it had, your own
  among them, in their order. A mark you set on one of them meanwhile, or after the batch, came later, so ⌘Z takes that
  back first; what another app changes in the tags between the batch and its undo is replaced by what they were before
  the batch. The undo knows the photos by their names, also those you gave them in Peekaboo since: another photo that has
  come to have the name of one of them gets its tags. Until a photo has its marks you can neither mark it, copy it nor take
  it away (`Still setting ★★★★ on the picks: wait for it to finish`), and when another job has one of the photos (a move
  to another disk, say) none is marked. With [`[rating] xmp`](#xmp-ratings) the sidecars of the RAWs among them are
  written, undone and redone with their photos, and the folder is listed once at the end. A sidecar that says it already
  is not written, and none is made just to say that a RAW has no rating, label or flag. When only the sidecar of a photo
  would change and the photo is locked, it is named and its sidecar left. A sidecar that cannot be put back is named, and
  the next ⌘Z tries it again, unless another app has left something there that is no sidecar.
- **Output into the folder you browse** (`exec:sips … --out {dir}/small-{name}`) is listed once, when the batch ends:
  the folder's rescans wait for it, as they do for every reject moved.
- A command that fails names the photo in the summary (`1 failed: IMG_0042.jpg: <the end of its error output>`); the
  others still run. The photos are those Peekaboo knows (the folder's tag read and every mark since), as for the
  rejects; of the selection, those selected as you press the key. Only one batch runs at a time.

### Rename

`file.rename` (`f2`, File › Rename…) asks for the photo on screen's new name in a sheet, prefilled with its name
without the extension, which it keeps. Its RAW (a [RAW+JPEG pair](#rawjpeg-pairs-and-sidecars)'s) and its `.xmp`
sidecars take the new name along: `IMG_0042.JPG` → `Wedding-001.JPG` renames `IMG_0042.CR3` to `Wedding-001.CR3` and
`IMG_0042.xmp` to `Wedding-001.xmp`. A RAW that another app added since the folder was listed keeps its name, and the toast says so. The
photo stays on screen under its new name, decoded as it was. `batch.picks:file.rename` (`shift+f2`, File › All Picks:
Rename…) and `batch.filtered:file.rename` rename every pick, or every photo the [filter](#filters) keeps, with one
template, in the order they are browsed, in the background (see [batches](#batches)); the sheet starts from the template
used last. `file.rename:<template>` renames without asking.

The name is a template of text and placeholders:

| Placeholder | Is |
|---|---|
| `{stem}`, `{name}`, `{ext}` | the name as it is now without its extension, with it, and the extension |
| `{index}`, `{index:3}` | the photo's place among those renamed together (1 for one photo), padded to 3 digits |
| `{count}` | how many are renamed together |
| `{date}`, `{time}` | when it was taken, `2024-08-20` and `121558` |
| `{year}` `{month}` `{day}` `{hour}` `{minute}` `{second}` | the same, each alone, padded (`08`) |
| `{camera}` | the camera's make and model (`Canon EOS R5`), without its serial number; empty when the file does not say |
| `{{`, `}}` | a brace: the sheet writes those of the photo's own name so |

```toml
[keys]
"ctrl+x f2" = "batch.picks:file.rename:{date}_{camera}_{index:3}"
"ctrl+x shift+f2" = "batch.filtered:file.rename:Wedding-{index:3}"
```

The capture time is the camera's clock, as the photo's EXIF says (`DateTimeOriginal`), read by the
[metadata sweep](#capture-time-order) (a photo it has not reached yet is read when renamed); a photo without one takes
its modification time, in this Mac's time zone. A `/` or `:` in the result becomes `-` and white space around it goes; a
name that would be empty, hidden (starting with `.`) or longer than a file name may be (255 characters, of which `é`
takes two and `한` three) is refused, and so is an unknown placeholder. While the folder is still being listed (right after
it opens, or another rename ends) nothing is renamed and the toast says to try again: the photo's RAW and sidecars are not
known yet.

- **Never over another file, nor into another shot's pair**: when a name is taken (by any file, a photo of the same
  batch too), or two photos would get the same name (`{date}` alone for a burst), nothing is renamed, and the toast says
  why (`Nothing renamed: IMG_0042.jpg and IMG_0043.jpg would both be named 2024-08-20 · {index} numbers them`). The name
  without its extension is what counts, in any letter case: `IMG_0042.jpg` is not renamed to `Wedding-001.jpg` while a
  `Wedding-001.CR3` or `Wedding-001.xmp` of another photo is there, which would become its RAW or its sidecar (`the name
  Wedding-001 is taken by Wedding-001.CR3`). What another app puts there while a batch runs is told (`Wedding-001.CR3 is
  beside Wedding-001.jpg now`). A name that differs only in letter case from the photo's own is its own. On a volume
  that cannot rename exclusively (an exFAT card, some network shares) the name is looked up right before each rename; a file
  made there in that instant could be replaced.
- **All or none of a photo**: when its RAW or a sidecar cannot be renamed (it is locked, its name would be too long), the
  photo keeps its name too, and the toast says why; the rest of the batch goes on. Should a file that has the new name by
  then not get its old one back either, the toast says that the photo is split, and ⌘Z puts it together again.
- **One step of undo**: ⌘Z puts back every name of the photo or the batch, with the sidecars each photo has by then,
  those written or made since included, and also when the photo was edited in place, or was moved to another volume and
  brought back by ⌘Z. A sidecar made since stays behind
  when its old name is taken or too long, or when it would become another photo's: a JPEG renamed alone goes back beside
  its RAW, and `IMG_0042.xmp` would be the RAW's. The toast says so (`Wedding-001.xmp keeps its name`). When another file
  took one of the old names, the photo and its files all keep the new ones and the toast says so; ⌘Z tries again once the
  name is free. Another shot's file that has come beside the old name keeps nothing from going back: the photo is listed
  with it then, and the toast says so (`IMG_0042.CR3 is beside IMG_0042.jpg now`). An app that saves a photo as a
  new file puts another one in its place: that one keeps the new name, and the toast says so.
- **Meanwhile you can go on browsing and marking**: a rating or a flag reaches its photo (and its sidecar) whether the
  batch has come to it or not, and its undo comes before the batch's. What you share, drag out, open with another app or
  hand to a command goes by the name the file has by then; the pixels of a photo you copied are those of the file that has
  its name when you paste. A renamed photo is not trashed, deleted, moved or copied until
  the folder is listed with its new name (at the end of a batch), and the toast says so; one that was not decoded yet
  cannot be opened until then. Nor is a photo marked or handed out that another app deleted while its name went to a
  renamed one (in another letter case too, where the volume ignores it): the toast says that it is no longer there.
- **One rename at a time**: until it is done and the folder is listed with the new names, another one, a batch and sharing
  all picks are refused, and the toast says so (those of [another app](#shortcuts-applescript-and-the-command-line)
  wait). ⌘Z and ⇧⌘Z come after it instead (three presses undo the last three
  changes, one after the other, renames or not), and what is refused stays so until they are done. Pressed while an undo or
  a redo runs that is no rename and takes its time (a photo comes back from another volume, say), they are refused, and the
  toast says so. One that fails ends
  those after it, and so does another file command that goes ahead (the Trash, a rating, Share); one that does nothing (a
  slot that is not set, a question answered with Cancel) leaves them. That listing takes a few milliseconds, about 0.1 s
  in a folder of 12,000 photos, and longer on a slow network share or while the subfolders of a large tree are still being
  listed.
- **Quitting stops the batch** after the photo it is at, as Esc does. The photos it has not reached keep their names; the
  others keep the new ones, as ⌘Z reaches back only to when Peekaboo was opened.
- The photo on screen stays as it is, zoomed, turned and at its frame, and so do the panes of [compare](#compare). The
  picks stay picks, the [filter](#filters) keeps what it kept, a [capture-time order](#capture-time-order) its places (in
  [one timeline from several folders](#one-timeline-from-several-folders) too), and the folder is listed once at the end. A
  photo opened on its own together with other files or folders stays in the set, at its place.

### Export

`file.export` (`cmd+e`, File › Export…, the [context menu](#share-drag-out-and-the-context-menu)) makes a new file of the photo on
screen, for the web or for whoever gets it: a JPEG or a HEIC of the size you say, turned and flipped as you see it, without the
place where it was taken. `batch.picks:file.export` (`cmd+shift+e`, File › All Picks: Export…) makes one of every pick, and File
› Filtered Photos: Export… one of every photo the [filter](#filters) keeps.

A sheet asks what to make. Return in it exports: a JPEG in full size, in a folder `Export` next to each photo, the first time,
and what you chose for the last export after that, whether of one photo or of many, also after a restart. (The answers are in
Peekaboo's defaults, `PeekabooExportRecipe`, not in this file.)

- **Long side** has the usual sizes and takes any number of pixels from 16 to 65535. **Folder** has your slots, and Other Folder…
  any other. **Name** is a template as for a [rename](#rename); the new file, or the first one, is named under it with its folder.
  When another file there has that name, the export gets a number as it is made.
- **For a key** is the same export as an action: select it, copy it (⌘C) and bind it under `[keys]` (in single quotes when there
  is a `"` or a `\` in it), or paste it under Add an action in Settings › Keyboard, and that key exports without asking.
- What cannot be is said there in red, and Export is off until it is put right: an unknown placeholder, a size that is no
  number, a slot that is no longer in this file. The sheet follows the slots: one that you add or change in Settings or here
  meanwhile is in it at once.
- Tab goes to every field, and Escape cancels. The answer is for the photo that the sheet named, or for the picks there are by
  then: when another photo, folder or filter came meanwhile, nothing is exported, and a toast says so.

`file.export:<recipe>` exports without asking, always in the same way:

```toml
[keys]
"ctrl+x w" = "file.export:size=2048 to=./Web"
"ctrl+x f" = "file.export:format=heic quality=90 color=original metadata=all to=~/Desktop/For Anna name={date}_{stem}"
```

| Setting | Values | Left out |
|---|---|---|
| `format` | `jpeg`, `heic` | `jpeg` |
| `size` | `full`, or the long side in pixels, 16 to 65535; a photo that has fewer keeps its own size | `full` |
| `quality` | 1 to 100 | `85` |
| `color` | `srgb`, `original` (the photo's own: Display P3, Adobe RGB, …; gray and CMYK files become sRGB) | `srgb` |
| `metadata` | `no-location`, `all`, `none` | `no-location` |
| `to` | a slot, a path, `ask` or `last`, as for a [copy](#move-and-copy) | `./Export`, next to the photo |
| `name` | a template as for a [rename](#rename), without the extension | `{stem}`, the photo's own |

The settings are separated by spaces, in any order, each once, with no space around the `=`. The value of `to` and of `name`
may have spaces in it, without quotes around it, but every `word=` begins a setting: a typo is an error of the config file
(`size must be full or a number of pixels from 16 to 65535, got big`), not a part of a folder's name. A folder with such a name
needs a slot.

- **Metadata**: `no-location` keeps the camera, the lens, the exposure, the dates, the author, the copyright, the title, the
  caption and the keywords (a place written in a caption or a keyword stays), and nothing else: no GPS, no city or country, no
  place in an XMP or a maker note, no preview and no gain map. `all` adds the GPS position, the comment and the IPTC fields:
  places, people, contact data (not IPTC's lists with details, as of the locations created and shown, which macOS does not
  write). `none` leaves the size and the colour profile. What other apps keep in an `.xmp` beside a RAW is never in it.
- **The picture**: 8 bits, always with its colour profile, and in SDR as it looks with HDR off. What is transparent is white. An
  animation gives its first image. A RAW gives the picture its camera embedded when that is as large as the export, else its RAW
  data, and always these when they are on screen (`j`, or `embedded_jpeg = false`); so does the RAW of a
  [RAW+JPEG pair](#rawjpeg-pairs-and-sidecars), which otherwise gives its JPEG. A photo that macOS cannot decode, a HEIC cut
  short say, gives no file: `Cannot export IMG_0042.HEIC: Damaged file or not an image`.
- **Nothing is ever replaced**: a name that is taken gets a number (`IMG_0042 2.jpg`). So does one that would make the
  export the JPEG of a RAW, or the photo of an `.xmp`, that is in that folder, and in a batch the name of a photo that was there
  when you pressed the key and is gone since: ⌘Z may bring it back. When the folder has exactly the same export already, nothing
  is made, and the toast says so (`IMG_0042.jpg is in Web already`).
- **In the background**, one after another: you can go on browsing at once (`Exporting IMG_0042.CR3…`, then `Exported
  IMG_0042.jpg to Web · 1.4 MB · ⌘Z`). What you turn after the key is not in it. Until it is done the photo is not trashed,
  moved, renamed or saved with its rotation (`Still exporting IMG_0042.CR3 to Web: wait for it to finish`), but rated and
  labelled as ever. A photo whose rotation is being saved, that is on its way somewhere with its RAW, or in whose folder photos
  are being renamed is not exported until that is done, and the toast says so. (A key that renames the photo and then exports
  it only renames it: give the export its name with `name=`.) A quit waits for the exports, until none was done for 30 s. A
  file is there under its name once it is whole.
- **⌘Z** puts the export in the Trash, unless you edited it meanwhile, and ⇧⌘Z takes it back from there. The photo itself is
  only ever read.
- **Every pick, or every photo of a filter**: `batch.picks:file.export` and `batch.filtered:file.export`, with a recipe or the
  sheet, make one of each, in the folder's order (`Exporting picks to Web: 12 of 37…`, then `Exported 37 picks to Web · 52 MB
  · ⌘Z`; one ⌘Z puts them all in the Trash). A photo turned on screen alone is not turned in them: [save its
  rotation](#save-the-rotation) first. Two photos of one name, from two folders, both go into one, the second with a number.
  What is there already is left out, so after three more picks the same key makes three more exports. With `{index}` in the
  name the photos after a new pick count on from it and are all made again, under other names: undo the first exports before
  that, or take a new folder.
- **Every photo is there, or named**: one that cannot be exported does not stop the others, and the summary says which those are
  (`Exported 34 of 37 picks to Web · 48 MB · 3 failed: Cannot export IMG_0042.CR3: Damaged file or not an image (also
  IMG_0050.CR3, IMG_0061.jpg) · ⌘Z`; it has room for 13 names). The same key again tries these once more. A full disk ends the batch,
  as Esc does (`· stopped: 21 not exported`).
- **You go on culling while a batch runs**, which may take minutes and gives way to the photos you look at: its photos are
  rated, trashed and moved as ever, also those it has not come to. One that is gone when its turn comes, or whose name
  another file has got since the key, is named as failed. ⌘Z undoes what you did since the batch began; the exports themselves
  once it has ended. A rename, a saved rotation, a print and another batch are refused until then (`Still exporting the picks:
  wait for it to finish`), and a photo exported on its own comes after the batch. A quit ends it after the photo at hand, and so
  does a ⌘Z that [goes past it](#move-and-copy), as it has not got on for a minute, and changes the folder it exports into.

### Save the rotation

`r`, `shift+r`, `|` and `_` turn the view alone, until you leave the photo. `file.save_rotation` (`cmd+s`, File › Save
Rotation) writes what they did into the photo's JPEG, in the background: the orientation in its header changes and nothing
else, so no pixel is compressed again, and Finder and every other app show the photo turned too. On screen nothing moves.
In [compare](#compare) mode it is the selected pane's photo. ⌘Z gives the file its bytes and its date back, and the view the
rotation. A photo you left meanwhile and came back to is shown as its file is.

- **A photo that has an orientation** (what cameras and phones write) is changed where it is: one byte of its EXIF, and one
  of its XMP when that names an orientation too, so that the two agree. It stays the same file, with its Finder tags, its
  permissions and access rules, the date it was made and its other names (hard links). Its modification date is new, so that
  backups and other apps notice; with `sort = "modified"` the photo has another place from the next listing on. In the
  order of names and of capture times it stays where it is, and a [filter](#filters) keeps it.
- **One without** gets it, and is a few bytes longer: a new file with all of the above but the hard links is written beside
  it, hidden, and takes its place in one step once it is whole and on the disk.
- **Whatever fails, the photo is as it was**: a full disk, a lock, an app that saved it meanwhile. Only a crash or a
  power cut while the new file is written can leave that hidden file (`.peekaboo-….tmp`) behind, never half a photo.
  Until it is done (about a hundredth of a second, more on a slow card), and while ⌘Z or ⇧⌘Z writes to it, the photo is
  not trashed, deleted, moved, copied, rated, labelled or flagged (`Still saving the rotation of IMG_0042.JPG: wait for
  it to finish`): a mark could go to the file that the new one replaces, and be lost with it. In a key's list of actions
  the mark goes before `file.save_rotation`, since the list ends at one that has to wait. A ⌘Z that comes to the save
  waits for it, as for a photo [on its way](#move-and-copy). Nor is a photo written to while it is being copied or [exported](#export).
- **What is not saved, and why, is what the toast says**: another format than JPEG (`only a JPEG can keep one without
  being recompressed`), a locked or a read-only file, a photo that changed since it came on screen, a damaged header,
  an XMP whose orientation cannot be changed in place; and for a photo without an orientation also a folder that takes
  no file, one with hard links, and one whose header has no room or whose further pictures (a gain map, a large
  preview) would be lost.
- **Of a [RAW+JPEG pair](#rawjpeg-pairs-and-sidecars)** the JPEG is written; the RAW is the original, and keeps its
  orientation. The toast says so, and `j` shows the RAW as it is. With the RAW on screen nothing is saved: the two may be
  turned differently by then, and the JPEG would get an orientation you have not seen.

### Shortcuts, AppleScript and the command line

Another app can run Peekaboo's actions, as their keys do, and get the photos browsed as files. It names a folder
under `[slots]`, by its full path there, and an app under `[apps]`, no other; with

```toml
[slots]
album = "~/Desktop/Album"
```

in AppleScript (Shortcuts › Run AppleScript, Automator, Script Editor):

```applescript
tell application "Peekaboo"
	open POSIX file "/Volumes/Photos/Wedding"
	with timeout of 3600 seconds
		run action "batch.picks:file.copy:album" -- "Copied 40 picks to Album · ⌘Z"
	end timeout
	list photos filter "picks" -- files, for the next step of the shortcut
end tell
```

In a shell (a terminal, Shortcuts › Run Shell Script, where the launcher's path is
`/Applications/Peekaboo.app/Contents/Resources/peekaboo`):

```sh
peekaboo ~/Pictures/Wedding
peekaboo --run meta.rate:5 nav.next
mkdir -p ~/Desktop/Small
peekaboo --list rating:4,label:red | while IFS= read -r photo; do sips -Z 2048 "$photo" --out ~/Desktop/Small; done
```

| Wanted | How |
|---|---|
| copy, move or trash the picks | `run action "batch.picks:file.copy:<slot>"`, `…:file.move:<slot>`, `…:file.trash` |
| copy them to any other folder, open them in any other app | do that with the files of `list photos filter "picks"` (`peekaboo --list picks`) in the script itself |
| [rename](#rename) the photo on screen, or the picks | `run action "file.rename:Wedding"`, `"batch.picks:file.rename:{date}_{index:3}"`; without a template the sheet asks for the name |
| the same for the photos a [filter](#filters) keeps | `view.filter:…` turns a criterion on or off, as its key does, so clear it first: `"view.filter:none"`, `"view.filter:rating:4"`, `"batch.filtered:file.copy:<slot>"` |
| [export](#export) the photo on screen | `run action "file.export:size=2048 to=<slot>"`: nothing is asked, and the answer comes once the file is there (`Exported IMG_0042.jpg to Album · 1.4 MB · ⌘Z`); an error when it is there already |
| export every pick, or every photo of a filter | `run action "batch.picks:file.export:size=2048 to=<slot>"`, `"batch.filtered:…"`: nothing is asked, and the answer comes once the last one is there (`Exported 37 picks to Album · 52 MB · ⌘Z`, or `All 37 picks are already in Album`); an error that names them when some could not be made |
| rate, label or flag the photo on screen | `run action "meta.rate:5"`, `"meta.label:red"`, `"meta.flag:pick"` |
| the same for every pick, or every photo of a filter | `run action "batch.picks:meta.rate:4"`, `"batch.filtered:meta.label:red"`: nothing is asked, and the answer comes once the last photo has it (`★★★★ on 35 picks · 2 had it already · ⌘Z`) |
| the same for the photos selected in the [thumbnail grid](#selecting-in-the-grid) | `run action "batch.selected:meta.rate:3"` while the grid is open. With it in front `run action "meta.rate:3"` means them too, as the key does; `"select.all"` selects every photo |
| anything else that has a key | `run action "<id>"`: the ids of [Actions](#actions) |
| the picks of a folder that is not open | no Peekaboo needed, they are Finder tags: `mdfind -onlyin <folder> 'kMDItemUserTags == "Pick"'` |
| a key of Peekaboo that runs a shortcut | `exec:shortcuts run "<name>" -i {path}` ([exec](#exec-commands)) |

`run action` answers once the action has ended, with the toast the window shows: a batch once its last photo is done,
a rename once the files have their names, `file.save_rotation` once the file has it, `file.export:…` once the export is made, `app.open` once the panel is closed,
`zoom.face` and `zoom.af_point` once they have zoomed. `file.share` and `file.share_picks` answer when macOS's share
sheet shows; what you choose in it is between you and it.

| Case | Answer |
|---|---|
| done | the toast: `Copied 40 picks to Album · ⌘Z`; empty when there is none (`nav.next`); the end of the folder is an answer too (`Last image`) |
| refused, failed (also in part) or stopped with Esc | an error (number -10000) with the toast's text: `No picks: P picks the photo on screen`, `Copied 12 of 40 picks to Album · stopped: 28 not copied · ⌘Z` |
| you said no, closed the picker, or left the name as it is | error -128, which ends a script quietly, as macOS's own dialogs do |
| an unknown id | an error: `Unknown action "nav.nxt" (did you mean "nav.next"?)` |
| nothing open, an empty folder, the window closed | `No image is open`; for a folder that is not there or cannot be read, the reason the window shows |
| a photo that cannot be opened | its file can be moved, copied, rated; a zoom or a rotation is an error with the reason |
| you opened a folder, went to another photo, or selected others, before it could run | `A folder was opened first: nothing done`, `Another photo came on screen first: nothing done`, `Other photos were selected first: nothing done` |
| a copy of the photos selected in the grid, when something else was copied before it was done | an error, and that stays on the pasteboard: `Something else was copied first: nothing copied`, `Another app copied something first: nothing copied` |
| `select.…` with the viewer in front, `batch.selected:…` without a grid | an error: `⇧T opens the thumbnail grid: photos are selected there` |
| what takes [one photo](#selecting-in-the-grid), with several selected in the grid in front | an error: `Delete Immediately: one photo at a time, and 3 are selected` |
| an undo or redo that waited for a [rename](#rename) or for a [photo on its way](#move-and-copy), when you did something else first, the change before it failed, or a minute went by | `Another action came first: nothing done`, `The change before it failed: nothing done`, `Still copying IMG_0042.JPG to NAS · ⌘Z again undoes the change before it` |
| `exec:` | an error: a script has a shell of its own |
| `file.print`, in a batch too | an error: macOS's print panel prints with Return, which you may be typing for something else when it comes. Press ⌘P or ⇧⌘P in Peekaboo, or print the files of `list photos` in the script itself |
| `app.import` | an error: Return imports in the window it opens. Press ⇧⌘I in Peekaboo |
| `file.export` without a recipe, in a batch too | an error: Return exports in the sheet it opens. Say what to make: `file.export:size=2048 to=<slot>`, `batch.picks:file.export:size=2048 to=<slot>` |
| a folder that is not under `[slots]` by its full path (`/…`, `~/…`), an app that is not under `[apps]` (`file.copy:~/Album`, an export without `to=`, `file.open_with:Preview`, in a batch too) | `file.copy:~/Album does not run for another app: name a folder by its full path under [slots] in config.toml`. Nor does a slot with a relative path (`./_keep`, `../Selects`): its folder depends on the path the photo was opened by, which the other app may have chosen. Nor does `last`: a script cannot know which folder that is. `ask` does. Your own bindings take any folder and app |
| a question of Peekaboo's is open | `Peekaboo is asking something: answer it first` |

- **Waiting**: commands run in the order they came, each once all it needs is there: the folder listed and the photo on
  screen shown; the folder's tags and its subfolders, unless it is about the file of that photo alone; for what needs
  the ratings in the photos ([`[rating] xmp`](#xmp-ratings)) or their capture times (a list, a batch rename or a batch of
  exports whose names count the photos in [capture-time order](#capture-time-order), `nav.next_burst`), those too; for a list,
  the end of a batch that moves or trashes photos, or exports into the folder; for a list and what goes by the names of files
  (`file.…`, `meta.…`, a batch, an undo, `view.slideshow`), the end of a [rename](#rename) and the folder listed with its new names; for `file.…`, `meta.…` and a
  batch, the folder listed again when a photo that could not go came back, or one that ⌘Z had gone past has ended, as it may
  lack its RAW until then; and for every action, the end of a menu that is open. A minute at most: then nothing runs, and the
  error names what is still missing (`Still reading the folder: try again in a moment`). `app.open`, `app.close`, `app.quit`,
  `app.make_default` and those of the config are about no photo and wait for an open menu alone. AppleScript gives up after
  two minutes unless `with timeout` says otherwise (`--run` waits a day); the batch goes on, and stopping the script does not
  stop it.
- **Which photo**: an action on the photo on screen (`file.trash`, `meta.rate:5`) means the one that is there when its turn
  comes, once the folder is listed, by the name it has then; a batch and a list, the folder that was open when they were sent. With the thumbnail grid in front and photos selected there it
  means these: the Trash, which takes one photo without a question, then asks.
- **Questions** (`file.delete`, a batch to the Trash, `file.rename`, `ask`, `app.open`) are asked as for a key, but
  Return does not answer the alert of one that deletes or trashes, nor the sheet of a rename, and the folders in the
  picker of `ask` have no keys, since you may be typing something else when it comes: click, or Escape for no. The
  window may be behind others, so `activate` first.
- **`list photos`** gives the file of each photo (of a RAW+JPEG pair the JPEG), in the order the window has, whatever filter
  is on there, or those that meet its own `filter`: `picks`, `unflagged`, `rejects`, `no_rejects`, `rating:1` … `rating:5`,
  `unrated`, `label:<colour>`, joined by commas. Several colours keep the photos with any of them, everything else must be
  met together. `--list` prints a path per line, and an error if a path has a line break in it.
- **Never half a list**: it is an error if the filter is unknown or has an empty part (`picks,`), if the folder is still
  being read after a minute, if one of several folders is not there or cannot be read, if a folder with its subfolders
  is past [its bounds](#subfolders), and if the files are too many for one answer of macOS (about 28,000 with paths of
  110 characters; the error says how many fit). It is what the window has: subfolders Peekaboo cannot read are left out,
  and photos can be in it whose files are gone: one opened by a path where nothing is, those of a folder that went away
  after it was listed (a card pulled out). A batch is not refused for a folder that is missing: it runs on the photos the
  window has, as its key does. Where that matters, ask for `list photos` first: its error names the folder.
- **`--run`** takes several actions and prints each answer; the first that fails ends it with exit status 1 and the
  error on stderr. `peekaboo --help` sums this up.

The first time an app sends a command, macOS asks you whether it may control Peekaboo; System Settings › Privacy &
Security › Automation lists the answers (Shortcuts wants its own Settings › Advanced › Allow Running Scripts too). An
app you allow can list, see and change the photos open in Peekaboo, also those macOS would not let it read itself. It can
have Peekaboo open any folder too, so allow only an app you would let into all that Peekaboo may read. Nothing of this is
loaded at launch.

### Open with

`file.open_with:<app>` looks the argument up in `[apps]` first, then treats it as a path (if it contains
`/`), a bundle id (`com.apple.Preview`), or an app name (`Pixelmator Pro`, searched in `/Applications`,
`/System/Applications` and `~/Applications`). `file.open_with_chooser` (`shift+e`) lists the apps that
can open the file, or [every one](#several-photos-at-once) of those selected in the thumbnail grid. A
[command of another app](#shortcuts-applescript-and-the-command-line) names one under `[apps]` only.

### Share, drag out and the context menu

- **Share** (`file.share`, `cmd+shift+s`, File › Share…): the photo on screen (in [compare](#compare), the selected
  pane's) goes to the macOS share sheet, at the pointer when it is over the viewer, else at its top.
  `file.share_picks` (File › Share All Picks…) shares every photo of the folder flagged Pick, in its order, as
  Peekaboo knows them (the folder's read and every mark since).
- **Drag out**: ⌥-drag the photo out of the window into Finder, Mail or any app that takes files: it drags the file (a
  copy; the photo stays in the folder), wherever the image is and whatever its zoom. A plain drag still pans a zoomed
  photo or moves the window. A drag back onto the window opens nothing. In the [thumbnail grid](#several-photos-at-once) a plain
  drag does it, as nothing else is dragged there.
- **Context menu**: a right-click (or control-click) on the viewer, below the title bar, lists Open With…, Reveal in
  Finder, Share…, Print…, Copy Image, Copy Path, Copy Name, Move to…, Copy to…, Export…, the rating, label and flag (the
  photo's own checked) and Move to Trash, with their keys; the photo's marks are checked as soon as its own tags are read. In
  compare mode it is about the pane under the pointer, which it selects. What cannot be done now, as while a batch runs, is dimmed,
  and so are Print… and Export… of a photo that cannot be opened (Copy Image copies its file).
- **In the thumbnail grid** the same menu is about the photo clicked, which gets the border. On one of the photos
  [selected](#selecting-in-the-grid) it is about all of them, and says how many at its top (`12 photos selected`, or `1 photo
  selected`); on another one about that one alone, and says so (`Only IMG_0042.JPG`) while the others stay selected. There is none
  on the ground. macOS 15's menu key (`control+return`) opens it for the photos selected, else for the one with the border, and
  beside it; where the border is on none of those selected, beside the nearest of them, which comes into view. If another photo has
  come on screen, or others are selected, by the time an item is chosen, it does nothing and says so.

The share picker and the menu are made when you ask for them: nothing of them is built at launch or as you browse.

#### Several photos at once

With photos [selected](#selecting-in-the-grid) in the thumbnail grid in front, these are about all of them, in the order they
are browsed. Of a [RAW+JPEG pair](#rawjpeg-pairs-and-sidecars) the JPEG goes, as from the viewer, and never a sidecar.

| | Other apps get |
|---|---|
| `file.copy_image` | the files: Finder pastes them all, Mail and Notes attach them, a plain text gets their paths. One photo alone also gives its pixels, as in the viewer |
| `file.copy_path`, `file.copy_name` | the paths or the names, one a line; one that has a line break in itself is left out, and named |
| `file.reveal` | a Finder window for each folder, with its photos selected; it asks first when they are in more than five |
| `file.share` | the files, in the macOS share sheet |
| `file.open_with_chooser` | the files, in one app of those that open every kind of file among them (for one photo those that the viewer offers for it); it asks before it opens more than 20 |
| a drag from one of them | the files. The photo you pull lies on top of up to four of the others, and macOS shows how many there are |

- A drag from a photo that is not selected takes that one alone. No drag changes what is selected. Escape ends it.
- After a click with ⌘ or ⇧ you can drag at once. After a plain click wait as long as a double click may take: a second press on the
  photo before that brings the viewer forward, and drags nothing.
- Other apps get copies, whichever key you hold: none can move or delete your photos through a drag. Dropped on a window of
  Peekaboo it does nothing.
- What was changed, replaced or deleted since Peekaboo listed it is not given to anyone, and the toast names it: `Copied 38 of 40
  photos · 2 failed: IMG_0042.jpg is no longer there (+1 more)`.
- What you copied stays on the pasteboard when Peekaboo quits.

### Print

`file.print` (`cmd+p`, File › Print…) prints the photo on screen, `batch.picks:file.print` (`cmd+shift+p`, File › All Picks:
Print…) every pick and `batch.filtered:file.print` every photo the [filter](#filters) keeps, in the order they are browsed,
on contact sheets or one a page. With photos [selected](#selecting-in-the-grid) in the thumbnail grid in front, `cmd+p` prints
these. macOS's print panel opens on the window with its preview, printers, paper and pages; its
**PDF** menu saves them as a PDF, or opens them in Preview, instead. Its section **Photos** says how they lie on a page:

- **On a page**: 1 to 12 *columns* and *rows* of equal cells over all that the printer can print on. The first time, several
  photos are 4 by 5 with their names; 1 by 1 is one a page. A photo alone (`file.print`, or a single pick) has the page to
  itself and turns the paper to its own shape.
- **Caption**: one line below each photo. *File name* is the name; where it is too long for its cell it is cut, but never in the
  photo's number, by which a client picks: `0043 Anna and …g 2026.jpg`. Of several numbers in a name that is the one that tells
  the photos of this print apart, not a year, a date or an ISO value they share; where it takes two, both stay
  (`…23_Canon EOS R5_001.jpg` and `…24_Canon EOS R5_001.jpg`, of two days). Photos of one name, from several folders, have
  the part of the folders' names in front that is not the same (`Ceremony › IMG_0001.jpg` and `Party › IMG_0001.jpg`, from
  `Ceremony/100CANON` and `Party/100CANON`), and a cut keeps enough of it. *Rating, flag and labels* adds `★3`, `⚑` (Pick) or `✗`
  (Reject) and a dot in the colour of each label, as they were when you pressed the key.
- **Photos**: each is whole in its cell; *Crop to fill* fills the cell and cuts off what does not fit, *Turn to fit* (for several
  photos) turns those a quarter that are larger so, with their captions. The photo on screen prints as it is turned there, all
  others as their files say.
- **The next print starts as the last one**, one photo and several each as theirs; a print that was cancelled or stopped changes
  nothing. The two are in Peekaboo's defaults (`PeekabooPrintLayoutOne`, `PeekabooPrintLayoutSeveral`), not in this file.
- **The picture**: 300 pixels an inch on paper, 200 in a PDF, never more than the photo has; Display P3 with its profile, in
  SDR. A RAW prints from the JPEG the camera embedded when that is large enough. A PDF holds the pixels alone: none of
  the file's EXIF or GPS, nothing of what was cut off.
- **In the background**: once the panel is closed you can go on browsing (the viewer's own decodes come first), open another
  folder or close the window. A toast tells the page it is at, then what it made (`Saved Wedding.pdf · 12 pages`). Batches,
  renames, a [rotation to save](#save-the-rotation) and the undo of either of these two wait for its end; every other undo
  works.
- **Esc stops it** (`Stopping…`, `Printing stopped`), as quitting does: nothing is printed, and no PDF is left. Until it has
  ended, Esc only stops it, as for a [batch](#batches).
- A photo that cannot be read, or is no longer there, is a grey box over its name, and the toast names it. If its folder is
  gone (a card pulled out), the print stops there. A file that was cut short (a copy that broke off) prints as far as it can be
  read, as on screen, and is named only when nothing can.
- Only you print: a [command of another app](#shortcuts-applescript-and-the-command-line) cannot.

### Import

`app.import` (`cmd+shift+i`, File › Import…) opens a window of its own, with or without a photo open, that copies the photos of
cards into a folder and checks each copy. Peekaboo looks for cards only while this window is open, unless you have it
[open by itself](#cards-that-open-the-window).

- **From**: every card that is in, and folders you add (**Add Folder…**: a copied card, a folder of a drive; not remembered).
  A card put in meanwhile appears, one taken out goes. A card is a volume with a `DCIM` folder whose medium comes out, or that
  is formatted as cameras do (exFAT, FAT); disk images, network volumes and other accounts' disks are never looked at. Each
  says what it holds and how much of it is new (`2,310 files, 96.4 GB · 1,204 new`), how many of its files were
  [imported before](#imported-before) and are not found now (`84 imported before, not found`), and how many of its files and
  folders cannot be read (`1 cannot be read`: a damaged card). Photos that are on two cards, as from the two slots of a camera,
  are new on both until they are copied: the second one says `all new, also on EOS_A`. The card that **To** or the second place
  is on is not ticked. Two folders of one name show where they are too (`Canon/DCIM`, `Nikon/DCIM`).
- **Eject** (the button at the end of a card's row) has macOS eject it; see [below](#eject-a-card).
- **Import** copies what is there when you press it: everything ticked is listed again then, and so it is whenever the window
  comes to the front, something is ticked or added, and at the end of an import. Pressed while a card that was just put in is
  still being looked at, it begins once that is listed, with both cards; until then **Stop**, or any change in the window,
  takes the press back.
- **To** and **Folder** are `[import] to` and `folder`. The line below them shows where the first photo goes. `{date}` is the
  day the camera wrote a shot's oldest file, so a RAW and its JPEG on one card never part at midnight; a plain name (`Kim and
  Lee`) keeps a wedding that ends after midnight in one folder. Return in the field imports into the folder just typed. A
  **To** that is not there (its disk is not connected) is never made.
- **Copy everything to a second place too** makes a second copy of every photo from the same read of the card, checked like the
  first and under the same name (`[import] backup`). The first tick asks for the folder; unticked, it stays known. The import
  does not go to one disk in silence: while the second place cannot be used, **Import** is off, and the window says why and what
  to do (`Backup is not connected. Connect it, choose another folder, or untick it.`). It cannot be **To**, lie in it or
  hold it. On one disk with **To**, also as another volume or partition of it, it helps against mistakes, not against a broken
  disk: the window says so when it can tell.
  - What is new, and what is there already, is about both places: a photo that only one of them lacks (the second place was
    added later, or was full the last time) is copied to that one, under the name it has in the other, unless that is another
    photo's there: then it gets one that is free in both. A photo that you trashed in **To** since the last import does not
    come back to it ([Imported before](#imported-before)). A second place that never had it gets it, as if it had been there
    from the start; one that had it and lacks it too does not.
  - Each disk needs room for what it lacks. Two places that share their free space (on one volume, or on two of one APFS
    container) need room for both.
  - The places are called by their disks (`Backup is full`), or by their folders when one disk has both or both disks have
    one name.
  - A disk that is full, can only be read or is taken out in the middle does not stop the other one, which gets everything; the
    progress says it at once. At the end `2,226 files copied to 2 disks and checked in 11 min.` stands there only when both have
    every file (`2 places` when they are on one disk, or when nothing tells, as with a server). Otherwise it names the one that
    has everything, and how many files are not on the other (`Backup is full: 812 files are not on it.`). **Import** then brings
    what is missing.
- **What is copied**: from a card every visible file in `DCIM`, and the clips that some cameras keep elsewhere
  (`PRIVATE/M4ROOT/CLIP`, `PRIVATE/AVCHD/BDMV/STREAM`); from a folder you add every visible file in it and its subfolders,
  also when it is a copied card with more than its `DCIM`, but for packages (a Photos library) and links. (Adding a card
  that is in the list only ticks it: add the folder beside its `DCIM` that you want too.) RAW, JPEG, video, sound,
  sidecars and what Peekaboo does not know: it may belong to the shoot. Only two lists that cameras keep for themselves in
  `DCIM` stay behind (`NC_FLLST.DAT`, `*.CTG`).
- **Names stay**, with the time a file was last changed (and made, where the disk takes it) and its Finder tags. Another photo
  of the same name becomes `IMG_0042 2`, its RAW, JPEG and sidecars alike, and so does one whose name a folder, a link or a
  hidden file has there; nothing is ever overwritten. A RAW on one card and its JPEG on another come together as a pair, and
  two cards that hold the same photos are copied once (once for each card when **Folder** has `{card}`).
- **What is there already** is skipped: a file in that folder with the same name (or the numbered one), size and time. When
  the time differs, or the size proves nothing since many files have it, the first and last 64 KB decide. The sidecar of a
  photo that is there stays as it is. Nothing is looked for in other folders. What was
  [imported before](#imported-before) and is not found in that folder is not copied again, and never said to be there.
- **Each file is checked**: it is read once from the card, written, flushed to the disk, read back from the disk and
  compared, and only then gets its name. Until then it is in the hidden folder `.peekaboo-import`, in **To** and in the
  second place alike, which goes at the end; so a file with its name is whole, whatever happened. Each card is read at its
  own pace, all at once; with two places, the slower disk sets the pace.
- **The card is only read**: nothing is written to it, renamed on it, deleted from it or formatted. There is no undo.
- **Stop** ends it within about a second, at whole files, and so does **Stop and Quit**, which Peekaboo offers when you quit
  meanwhile. **Import** then goes on where it stopped (**Import Anyway**, when it was that and photos are left that only it
  copies: the window names the button). The window can be closed: the import goes on, and a toast says how it went. The Mac
  does not go to sleep meanwhile, unless its lid is closed.
- **At the end** the window says how many files were copied and checked, and names every file that was not, with the
  reason (`EOS_DIGITAL/DCIM/100CANON/IMG_0042.CR3: Input/output error`), a card or a disk that was taken out, a folder that
  was moved or renamed meanwhile and a disk that is full. A file or folder of a damaged card that macOS cannot even look up is
  named too. A bad file does not stop the others.
  This stays until you change something in the window. Once it shows something else (the next card, another place in
  config.toml), or was closed, what is to be copied now comes first, and a second line says what the last import was about:
  `Last import, from EOS_DIGITAL to Macintosh HD and Backup: 2,226 files copied to 2 disks and checked in 11 min.` When
  **Import** is off though there is something to copy, the window says why here too, also after an import (`Not enough space on
  Backup: …`).
- **Show Photos** opens the folders that the photos went to, in **To**, or in the second place when To takes nothing more or
  only that one has them all (after an import that neither has whole: the one with more photos). It works from the first photo
  on: begin to look through them, and to mark them, while the rest is copied (the window stays, and the import goes on). The
  new ones join within a few seconds, whenever you pause for half a second, or after ten seconds without a pause; the photo on
  screen, its zoom, the filter and the selection stay as they are. Only a selected photo whose RAW or JPEG comes later, from
  the other card, leaves the selection, as what you do with it would take that file along: select it again.
  Pressed again it brings the viewer back as you left it, also when you browse **To** with its subfolders. When the photos have
  gone to another folder since (`{date}`: the next day), it opens that one too, at the photo you were at. With a photo of another
  folder on screen it opens the import's again.
- 1 GB stays free on the startup disk: an import that would take it does not begin.
- Only you import: a [command of another app](#shortcuts-applescript-and-the-command-line) cannot.

#### Eject a card

The button at the end of a card's row ejects it, with every volume that is on it: `Eject EOS_DIGITAL and DATA`, as its tooltip and
VoiceOver call it. **Take the card out when the row says `can be taken out now`**, not before. Beside that it says what is known of
its photos: `2,310 copied and checked`, `1,106 of 2,310 files not copied`, `84 imported before, not found`, `nothing new`, or that
they were not compared. Photos that another card has too are copied from one of the two: the other one says `2,310 files not
copied, also on EOS_A` until they are, and then `2,310 copied and checked from EOS_A`. Ejecting deletes nothing and asks
nothing, also when photos are not copied yet, and what the window says of the last import stays. The row stays too, until
another card is put in or the window is closed.

- A folder that you added has no button, nor has a card that macOS cannot eject, or a drive with other volumes that is no card.
- It is off while photos are copied from the card or to it (**To** or the second place is on it), and while photos that it has too
  are copied from another card. While an import goes on with other cards, a card may go as soon as its row says `2,310 copied and
  checked`: each of its files was read back, has its name in every place, and those disks were told to keep them. One with a file
  that could not be copied or read stays until the end, where the window names that file.
- A row is about the card that was in when it was made, never about the next one of the same name. One that you take out without the
  button while photos are copied says `taken out`, with how many were copied and checked if that was all of it. It goes when
  another card is put in, and that one is looked at when the import ends, as every card that comes in meanwhile.
- Whatever else Peekaboo reads on the card ends first. The viewer leaves its photos, keeps those of other folders that it
  shows with them, and is back where it was when the card stays; ratings that are still to be written into sidecars there are
  written first. A copy, a move, an export or a print that is still going on keeps the card in (`EOS_DIGITAL could not be ejected:
  Peekaboo is still copying the picks.`), and so does another app (`it is in use`); then press it again later. Another volume of the
  card that was mounted just before the press keeps it in too, and the window names it: press again to eject both.
- Nothing is imported from a card while macOS ejects it, nor onto it: the window then asks for another **To** or second place.
- macOS may take a while to write what other apps left for the card: until it is done the row says `Ejecting…`, and after ten
  seconds to leave the card in. Everything else goes on. With the window closed, the viewer says how it went.
- When macOS has unmounted a card but reports an error, its row says that instead of `can be taken out now`: `EOS_DIGITAL is not
  mounted any more, but macOS reported: …`.

#### Cards that open the window

**Open this window when a card is put in**, at the bottom of the window (`[import] open_on_card`, off at first), has it opened by
the next card, also while another app is in front. Peekaboo has to be running for that. macOS may ask once whether Peekaboo may read
removable volumes. Nothing is imported before you press **Import**, and the window takes no key and no focus: what you type goes on
going where it went.

- Only a card opens it (as **From** has them), a second after it was put in: no other disk, disk image, server or phone.
- It stays away in full screen and while you look at a photo in Peekaboo; the viewer then says `“EOS_DIGITAL” is in: ⇧⌘I opens the
  import window`. So it does while an import goes on whose window you closed. Where nobody would see that, as the viewer is closed,
  in the Dock, on another Space or behind other windows, the window opens. While you step through photos, during a slideshow and
  while Peekaboo asks something, also in its Settings, it waits for the end of that.
- A card that was in when Peekaboo started does not open it, nor one that macOS mounts again when the Mac wakes up or its reader is
  plugged in, unless there is a newer photo or clip on it since. Nor does any while Peekaboo is hidden, or another user is at the Mac.
- After the Mac has slept, nothing tells a card that you take out and put in again from one that macOS mounts again: without a new
  photo on it, it does not open the window the first time, but does so the next.

#### Imported before

A photo that you trashed, renamed, edited or moved to another folder in **To** since it was imported does not come back from a
card that was not emptied, and no photo that is in **To** comes a second time once **Folder** is changed. The window says how
many files those are: in the row of the card (`84 imported before, not found`), above the buttons (`84 files were imported
into Pictures before, but are not found in Pictures/2026-12-26, the only folder looked into`) and at the end.

- **That is all it knows.** Peekaboo looks only into the folder that each photo would go to now, and for the file as it came from
  the card. It may be there under another name or edited, or in another folder of **To**, when you moved it, renamed the folder
  or changed **Folder**; or in no other place than on the card: look for it yourself before you format that. Peekaboo never says
  of such a file that it is there.
- **Import Anyway** stands at the left of the buttons while there are such files. It copies them with everything that is new,
  in this one import, also when another folder of **To** has them; the next one leaves out again what is not found by then. Of
  a card that comes in after the press it copies only what is new. It is missing when there is no room for them, which the
  window says.
- It is about this **To**, the folder itself, whatever it is called and wherever it is on its disk. Any other place gets
  everything that is not there: another disk, also under the same name, another Mac's, a folder inside **To** and the one
  around it. A second place is remembered for itself, as **To** is.
- The same photo is one with the same name, size and time on the card (but for a whole number of quarters of an hour, by which
  a time zone moves the times of a FAT disk) and the same content: the first 64 KB of a RAW, a JPEG and a HEIF, which hold
  when and by what camera it was taken, and the first, the middle and the last 64 KB of every other file. Everything else is
  copied, such as the photos of a formatted card that counts from the same number again and a sidecar that changed since.
  To compare thousands of files takes a card seconds: the window says at once how many there are by name, size and time, and
  puts it right when they are read, once while the card is in and the window open; a press on **Import** waits for it.
- For this Peekaboo keeps the file `~/Library/Application Support/com.thilllon.Peekaboo/imported`, on this Mac and for you
  alone: 16 bytes for each copy, two hashes (of the folder with the file's name, size and time, and of its content), without
  any name, path, date or picture. 100,000 photos take 1.6 MB; it only grows.
- **To forget everything**, delete that file. Then, and whenever it is damaged or cannot be read or written, photos that are not
  there come again, and nothing else happens: an import never fails because of it.
- A photo is remembered once its disk was told to keep it: at the end of an import, also of one that was stopped, and about
  every minute until then. So after a crash what came in the last minute may come again. What a disk that failed or was taken
  out got since then is not remembered, nor is what earlier versions of Peekaboo imported. A server that gives its volume no
  number of its own cannot be told from another one: nothing is remembered for it.

### Default viewer

Peekaboo registers for image types as an alternate viewer, so it appears in Finder's Open With menu
without taking over. Settings › General shows which app opens each image type and makes Peekaboo the
default for one type or all of them; `app.make_default` (Peekaboo menu, or bind it to a key) does all
of them, and so does Finder › Get Info › Open with › Change All….

## Examples

Each example is a whole file on its own: what it does not set keeps its built-in default (no
`[keymap] defaults`, so the built-in keymap is under its `[keys]`). In the file Peekaboo writes, change
the same values in place instead, and add the bindings to its `[keys]`, where a key is bound once (move
`"view.play_pause" = "k"` before binding `k` to something else).

A culling setup: keepers and rejects next to the photos, one-key keep, rate-and-advance on plain keys (`a` turns
it off for a while), and a target of 40 picks.

```toml
[rating]
auto_advance = true

[cull]
target = 40

[slots]
1 = "./_keep"
2 = "./_rejects"
3 = "~/Pictures/Portfolio"
keep = "./_keep"

[keys]
"k" = "file.move:keep"
"shift+k" = ["file.copy:3", "nav.next"]
"tab" = "none"
```

Editors and scripts:

```toml
[apps]
editor = "com.pixelmatorteam.pixelmator.x"
preview = "com.apple.Preview"

[keys]
"ctrl+x o" = "exec:open -a ImageOptim {path}"
"ctrl+x c" = "exec:cp {path} ~/Desktop/"
"ctrl+x m" = "exec:sips -Z 2048 {path} --out ~/Desktop/{name}"
"o" = "file.open_with:preview"
```

Vim keys, a gray background and native full screen:

```toml
[keymap]
vim = true

[view]
background = "gray"

[fullscreen]
mode = "native"

[keys.zoomed]
"space" = "pan.down"
```
