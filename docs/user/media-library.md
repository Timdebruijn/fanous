<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->

# Media library

Use this page to get a show's content into Fanous and onto a layer: how the
library and its numbers work, which files play as they are, how a file gets
in and what a transcode changes, the library on a second Mac, and what a Mac
can play. Every control of the Media screen is in
[Media screen](screens/media.md); cameras, displays and Syphon are in
[Live inputs](live-inputs.md); the content Fanous draws itself is in
[Built-in content](reference/built-in-content.md). Terms are in
the [glossary](reference/glossary.md).

Creating folders, importing and transcoding need the programmer role and
are refused while the show is locked, as are putting a file on a layer from
the UI and changing the library root. The lock refuses new jobs; jobs
already queued or running go on. Cancel and Remove in the ingest queue and
Rescan keep working under the lock. Show mode, not the lock, pauses ingest.

## The library and its numbers

The library is a folder on the Mac's own disk: `~/Movies/Fanous Library`
unless you change it. The console picks media by two numbers, folder and
file (Layer channels 3 and 4, sent as plain values, 1 to 255); the project
and the cue list store those numbers, never paths or names, so a show runs
on any Mac whose library has the same numbers.

```
Fanous Library/
├── 001_Opening/
│   ├── 001_intro_loop.mov
│   ├── 002_title.png
│   ├── 005_Flames/                 an image sequence: flames_0001.png, flames_0002.png, …
│   └── _originals/002_title.psd    ignored
├── 012_Show/
│   └── 004_intro_loop.mov
└── _incoming/                      uploads on their way in
```

| Rule | Detail |
|---|---|
| The number | The first one to three digits of the folder or file name, 1 to 255. Anything may follow: `001_Name`, `12-Show`, `7 intro.mov` |
| Invalid names | No digits in front, 0, above 255, four or more digits, or a duplicate number in the same folder (the name that sorts first keeps the number). Such items are listed with a red **invalid name** badge and the reason, and cannot be reached from the console: rename them in Finder. Every file in a folder with an invalid number is invalid with it |
| Unreadable | A file macOS cannot open at all (a `.webm`, `.mkv`, `.mxf`, `.wmv`, `.flv`, `.ogv`, `.asf`, `.f4v` or `.divx`, whose reason reads "AVFoundation cannot open .webm files"; a damaged file; a movie whose header gives no usable length, "unknown duration"; a movie whose header claims more than 1000 frames per second, "frame rate above 1000 fps"; a sub-folder that is no image sequence; a file the engine stopped on twice while reading it, "the engine stopped twice while reading it: replace or re-save the file to try again") shows a red **unreadable** badge with the reason and no Transcode button: convert it on another machine |
| Ignored | Folders and files whose names start with `_` or `.`, and files that are not media: a file is media when it is a still or has one of these extensions: `.mov`, `.mp4`, `.m4v`, `.avi`, `.mkv`, `.mxf`, `.webm`, `.mpg`, `.mpeg`, `.m2ts`, `.mts`, `.ts`, `.wmv`, `.flv`, `.3gp`, `.3g2`, `.ogv`, `.vob`, `.dv`, `.qt`, `.m2v`, `.f4v`, `.asf`, `.divx` (a TypeScript `.ts` file therefore shows as unreadable). The list is the same on every Mac |
| Watched | A change in Finder shows up within a moment; **Rescan** on the Media screen forces it |
| Folder 0 | Not on disk: built-in content and live inputs ([Built-in content](reference/built-in-content.md)) |

A layer that points at a number that does not exist, or at a file that is
not playable, reads "no file N in folder M" in red on the Layers screen; at
a file listed as stopping the engine twice it reads the file's name and
that reason.

![The Media screen: the folder list on the left, the files of folder 1 as tiles, the ingest queue below](images/media.png)

## Build the library for a show

1. **Agree the numbers** with whoever programs the console: a list of folder
   and file numbers per cue, before anything is copied. The numbers are what
   the cues store.
2. **Make the folders** on the Media screen with **New folder** (number and
   name), or in Finder. The library folder opens in Finder with Go › Go to
   Folder and `~/Movies/Fanous Library`.
3. **Copy the files in with Finder**, each renamed with its number in front:
   `003_logo.png`, `012_walk-in.mov`. An image sequence goes in as a
   numbered folder of frames (below). The only files you upload with
   **Import…** instead are the ones that need a transcode anyway and sit on
   another computer.
4. **Read the tiles** on the Media screen: no badge means the file plays;
   yellow **needs transcode** means pick a codec and press **Transcode**;
   red **invalid name** means rename it in Finder.
5. **Test every file on a layer**: select the tile, **Play on layer**, and
   look at the Layers screen (the row reads the file with a green dot). From
   the console the same file is folder and file on channels 3 and 4, with
   the fixture's home values loaded
   ([Console setup](console-setup.md#channels-that-bite)). A cue that
   sends the same folder and file again does not restart the clip; that is
   Retrigger (channel 50). A change of file starts at the in point.
6. **Before the show**: no yellow badges left (a layer on such a file reads
   "no file N in folder M" and fails the readiness item **No decoder
   errors**; a tile no layer uses is not checked), the library on the
   internal disk with more than 10 % free, no transcode running.

| You have | Do |
|---|---|
| A `.mov` in ProRes or HAP from an editor or a media team | Copy it in with Finder; it plays as it is. Do not Import it: Import re-encodes it |
| A phone `.mp4` or `.mov`, a web download, anything H.264 or HEVC, a rotated ProRes `.mov` | Copy it in, then **Transcode** on its tile; or **Import…** it from any computer |
| A still (PNG, JPEG, TIFF, HEIF, GIF, BMP, WebP, EXR) | Copy it in; it plays as it is |
| A folder of numbered frames | Copy the folder in as `NNN_name/`; the frames inside need no numbers; then **Transcode** it at the frame rate in the tile's **fps** field (25 unless you change it). Pick ProRes when the frames are not a multiple of 4 wide and high: HAP refuses such a sequence |
| A HAP file in another container than `.mov` | It cannot be transcoded (macOS cannot decode HAP): remux it to a `.mov` on another machine, then copy it in |

## What plays as it is

Fanous plays two codec families directly, both **all-intra** (every frame
stored whole, so the player can jump, scrub, reverse and chase timecode):

| Plays as it is | Notes |
|---|---|
| **ProRes** 422 Proxy, LT, 422, 422 HQ, 4444, 4444 XQ, in a `.mov` | Decoded by the chip's ProRes engine, which is why the base M1 is not supported. A few very small frame sizes (64 × 48, 256 × 64) fall back to the software decoder, which the log notes. 4444 carries alpha |
| **HAP**, HAP Alpha, HAP Q, HAP Q Alpha, HAP Alpha-only, HAP R, in a `.mov` | Unpacked on the CPU, read by the GPU as texture blocks; files several times the size of ProRes. HAP HDR (`HapH`) does not play: it shows as needing a transcode, which macOS cannot do for HAP, so convert it to ProRes 4444 on another machine |
| **Stills**: PNG, JPEG, TIFF, HEIF, GIF (first frame), BMP, WebP, EXR | Loaded once; 16-bit images become 8-bit |

Everything else macOS can open shows a yellow **needs transcode** badge and
cannot be put on a layer until it is transcoded: H.264, HEVC and every other
codec, also in a `.mov`; a ProRes or HAP file in another container (`.mp4`,
`.m4v`, `.qt`, `.3gp`, `.3g2`, …); phone footage with a rotation flag; and
image sequences. Long-GOP codecs such as H.264 are refused on purpose: they
cannot scrub, run in reverse or chase timecode reliably. A container macOS
cannot open (`.webm`, `.mkv`, `.mxf`, `.wmv`, `.flv`, `.ogv`, `.asf`,
`.f4v`, `.divx`) is listed too and reads red **unreadable**, "AVFoundation
cannot open .webm files". Convert it on another
machine. A file with an extension after `.mxf` in the list above never takes
a number from a `.mov`, `.mp4`, `.m4v`, `.avi`, `.mkv` or `.mxf` file, a
still or a sequence folder in the same folder: on a shared number it is the
duplicate. A movie in a codec Fanous cannot decode (H.264, HEVC) has no thumbnail: its tile is
black.

<img src="images/media-needs-transcode.png" width="218" alt="A tile with the yellow needs transcode badge, the line H.264 · 720p25, the codec list reading HAP Q and the Transcode button">

```mermaid
flowchart TD
  file["A file in a numbered folder"] --> name{"Name starts with 1–255,<br>no duplicate?"}
  name -- no --> invalid["Red: invalid name. Rename it in Finder"]
  name -- yes --> kind{"What is it?"}
  kind -- "a still" --> still["Plays as it is"]
  kind -- "a .mov in ProRes or HAP, not rotated" --> native["Plays as it is"]
  kind -- "a folder of frames" --> seq["Yellow: needs transcode.<br>Pick a codec, press Transcode"]
  kind -- "any other movie" --> other{"Does macOS open it?<br>(not .webm, .mkv, .mxf, .wmv, .flv,<br>.ogv, .asf, .f4v, .divx)"}
  other -- no --> skipped["Red unreadable, with the reason:<br>convert it on another machine"]
  other -- yes --> hap{"HAP inside?"}
  hap -- yes --> haphand["Cannot be transcoded: remux it<br>to a .mov on another machine"]
  hap -- no --> transcode["Yellow: needs transcode.<br>Pick a codec, press Transcode"]
```

**What to ask a content maker for.** ProRes 422 HQ in a `.mov`, ProRes 4444
when it needs transparency, or HAP Q; the canvas size and frame rate
(1920 × 1080 at 60 fps unless you change them on the Outputs screen's
Canvases tab, [Outputs and mapping](outputs-and-mapping.md#canvas-size-and-frame-rate));
square pixels; Rec.709; 8-bit. Audio as stereo.

## Getting files in

| Way | When | What happens |
|---|---|---|
| **Copy in Finder** into the numbered folder, named `NNN_name.ext` | Anything that plays as it is, and anything you will transcode on the Mac | It is listed within a moment and plays as soon as the engine has probed it |
| **Import…** on the Media screen (programmer) | A file that needs a transcode and sits on another computer | The file is uploaded to `_incoming/`, re-encoded and placed in the folder with the lowest free number (a gap is filled first; any numbered file counts, media or not) and the name `NNN_<original name without its leading digits>`; the temporary copy is removed. Check the number it got when a cue depends on it |

Import re-encodes **every** movie, ProRes included, to ProRes 422 HQ (ProRes
4444 when the source has alpha), so a playable ProRes file gains a
generation of loss and a bigger file: copy it in instead. A still is copied
as it is. One file uploads at a time; the list under the toolbar shows each
as waiting, uploading, queued or failed. A HAP file cannot be imported (macOS
cannot decode it). A container macOS cannot open at all (a `.webm`, `.mkv`,
…) uploads, but its job in the ingest queue fails with the same reason the
library gives, "AVFoundation cannot open .webm files". Nothing is placed in
the folder: the uploaded copy waits in `_incoming/` in the library root,
which the Media screen does not list, until you **Remove** the job, which
moves it to the Trash (the file on your own computer is not touched). Convert
the file on another machine and import the result.

<img src="images/media-playbar-transcode.png" width="1130" alt="The selected-file bar for a file that needs a transcode: 1 · 001_phone.mp4 and the caption Transcode this file first to play it">

## Transcoding

On a **needs transcode** tile pick the codec and press **Transcode**; the
button reads "Queued" while the job waits. The result is `NNN_name.mov`
with the same number, and the original moves to `_originals/` in the folder.

| Codec | Pick it for |
|---|---|
| **HAP Q** (the default) | Most clips: light to play, good quality, large files. Fanous writes HAP only at a width and height that are multiples of 4 (854 × 480 and 1366 × 768 are refused): pick ProRes for those. A HAP file of such a size from another tool plays as it is |
| **HAP** | Lighter still, lower quality |
| **HAP Alpha** | A clip with transparency, HAP-style |
| **ProRes 422 HQ** | Most clips when disk space matters more than CPU, and any size; what Import uses |
| **ProRes 4444** | A clip with transparency at full quality |

A movie with alpha is promoted to ProRes 4444 or HAP Alpha whatever you
pick; HAP Q Alpha cannot be written. For phone clips at 1080p either HAP Q
or ProRes 422 HQ plays fine; audio survives in both.

<img src="images/media-ingest-running.png" width="1396" alt="The ingest queue with one job: 001_phone.mp4 to 004_Extras/001_phone.mov, HAP Q, transcoding 14 %, a progress bar and Cancel">

```mermaid
flowchart LR
  src["Import… or Transcode"] --> q["Ingest queue: one job at a time,<br>low priority, yields to the show"]
  q --> show{"Show mode on?"}
  show -- yes --> paused["Paused until show mode ends"] --> q
  show -- no --> run["transcoding N %"]
  run --> done["done: NNN_name.mov in the folder,<br>the original in _originals/"]
  run --> failed["failed, with the reason: Remove it,<br>fix the cause and press Transcode again"]
  run --> cancelled["cancelled: press Transcode again when wanted"]
  done --> gone["Leaves the list a minute later"]
  cancelled --> gone
```

A HAP Q transcode of 1080p runs at about 11 frames a second on the M1 Pro,
so a 25 fps clip takes about two and a half times its length; ProRes at
1080p is not measured. The queue survives an engine restart; a job that was running starts over, once: when the engine stops during the
same job a second time (a crash, or a power cut; also while it waits in show mode), it fails with "the engine stopped
twice during this job". Failing moves or deletes no file: the source is where the job left it, and so is any output it
already wrote. When the engine stopped after the result was in the folder but before the original was put away, the
restart moves or deletes nothing: the job is done and reads "the original was left in place: the engine stopped before
it was put away" until you remove it (an upload's copy stays in `_incoming/` until then; **Remove** moves it to the Trash, as
for a failed upload). If the result was removed in between, the job fails with "the engine stopped before this job was done,
and its output is missing". Jobs can be
queued in show mode, but they wait until it ends. The status bar shows the
running job's progress; do it before the show.

<img src="images/media-folder-after-transcode.png" width="1130" alt="Folder 4 after the transcode: the tile reads phone.mov, HAP Q · 720p25, with no badge">

### What a transcode or import changes

| Source | Result |
|---|---|
| Phone footage with a rotation flag (portrait) | Upright: the quarter turn or flip is applied to the pixels exactly, width and height swap, alpha and pixel aspect come along |
| A rotation that is not a quarter turn or flip | Rendered through a composition, which loses alpha and writes the display size with square pixels |
| Anamorphic (non-square pixels, 1440 × 1080 shown as 16:9) | The pixel aspect ratio is kept; the layer draws the file at its display width and the tile shows that width (`1920×1080p25`) |
| Variable frame rate (a screen recording, some phone footage) | Written at a constant rate, the source's fastest frame interval up to 60 fps; one short frame in the source can double the output rate. A constant-rate source keeps its rate, also above 60 |
| Rec.601 colour (SD, some cameras) | Converted to Rec.709, which is what Fanous plays; a 601 file played without a transcode is taken as 709 and looks slightly off |
| 10-bit ProRes | Kept at full precision in ProRes (not on the odd-rotation path, which is 8-bit); HAP is 8-bit |
| Audio | Channels and layout as in the source; compressed audio (AAC) becomes 24-bit LPCM, so the file grows; the sample rate is kept within 8 to 192 kHz |
| An image sequence | A movie in the codec you pick (HAP Q by default, no alpha promotion: pick ProRes 4444 or HAP Alpha for transparency; ProRes when the frames are not a multiple of 4 wide and high), at the tile's **fps** (25 by default, 1–240) |

## Image sequences

Put a folder of images inside a numbered folder and number the folder like a
file: `001_Opening/005_Flames/` with `flames_0001.png`, `flames_0002.png`, …
The frames themselves need no numbers; at least two, all the same size,
played in name order. The tile reads "N frames" and **needs transcode**.
The tile has an **fps** field under the codec list (25 by default, 1 to 240):
the movie is written at that rate. The engine's command line on the Mac does
the same:

```bash
/Applications/Fanous.app/Contents/MacOS/fanousd ingest ~/Movies/Fanous\ Library/001_Opening/005_Flames ~/Movies/Fanous\ Library/001_Opening/005_flames.mov --fps 30 --codec prores4444
```

Then move the frame folder out of the library (or into `_originals/`), so
the number is not a duplicate.

## Thumbnails and probing

The engine reads each new file once (codec, size, frame rate, duration,
alpha, audio), makes a thumbnail (a playable movie's middle frame, 320
pixels wide; a still's longest side at 320; a sequence's first frame; none
for a movie in a codec Fanous cannot decode, such as H.264) and caches both under
`~/Library/Application Support/Fanous/cache/`. A tile reads "probing…" until
then, and a layer pointing at the file shows "no file" until the probe is
done. The same thumbnails go to a console over CITP and stand in on the
Layers screen for a layer that shows nothing. A file that changes, moves or
is renamed is probed again, and a layer whose open of it failed opens it again once it is read. A file listed as
unreadable is read again only when it changes or at **Rescan** on the Media screen (after fixing its permissions, or
when its network volume was slow; in show mode the re-read waits until show mode is left); one the engine stopped on twice (below) only when it changes. A file that is still being
written (a copy in Finder, an export) is read once neither its size nor its date has
changed for 2 seconds; until then its tile reads "probing…". A file the engine stopped on while reading it, while a layer opened it or
while it was decoded as an image mask (a crash, or a power cut) is read once
more at the next start; after the second time in two starts in a row it is listed as unreadable and not read again until it changes,
so a file that crashes the engine while it is read cannot keep it from starting (a still used as an image mask that
is listed so is treated as a missing mask). For a layer this covers the open and the movie's first frames (the
first eight, for five seconds at most), and a frame that takes over a second to decode until it is done (a Force Quit
or a power cut then; a normal quit is not counted). An open that hangs (a volume that went away) or a frame that never
finishes stays in that window for the rest of the run, so a Force Quit, a kill, a power cut, or macOS ending an engine
stop that takes too long, in that run, counts against that file even when the file is fine. A frame that takes long is
counted apart from the open: a stop in the open and one in such a
frame are not two of a kind, and a playback of the file that decoded its first frames and has stopped without such a
frame starts that count again; a stop at a
later frame of a file whose first frames decode is not counted. A damaged frame there is normally a decode error,
and the layer skips it (see [The picture is frozen](troubleshooting.md#the-picture-is-frozen)). After an update that rewords the reasons, every file that is not playable
(needs transcode, unreadable) is probed again once and shows "probing…" until then; playable files and files listed
as stopping the engine twice are not touched. The cache is saved every 200 files or 2 seconds while files are read,
when the reading is done and when the engine stops, and not in show mode (it is saved when show mode ends), so after a
crash the files read in the last moments show "probing…" once more; in show mode nothing is saved until it ends, so
after a crash during a show every file read in it is read again. The cached results and thumbnails of files that
left the library are removed. In show mode a new file is still read, so a layer can play it, but its
thumbnail waits until show mode ends (making one decodes on the graphics card the show uses); its tile shows none until
then.

## Audio

A movie's audio plays in one stereo mix with every other layer, on the Mac's
default output device or the one chosen on the Outputs screen's
[Audio tab](screens/outputs.md#audio-tab); there is no routing per layer. A
chosen device that is not connected plays nothing, never the Mac's speakers
instead: the tab says "Not connected: no sound plays" and the readiness item
**Audio device connected** fails. The sound is timed to
when it is heard: the latency the output device reports is taken off (the
log's "audio output opened" line names it), so AirPlay and Bluetooth play
too. A display or LED processor that delays the picture is covered by the
Audio tab's Offset (`audio.offsetMs` in `settings.json`, −200 to +200 ms,
positive plays the sound later); set it after a clap check, and see the
[known limitations](reference/known-limitations.md#media-and-inputs) for
what a positive offset does to a retrigger. Per layer, the Audio
volume channel (48, 0 by default, so a clip is silent until the console or a
cue raises it) and Audio pan (49) apply, and a dissolve crossfades the sound
with the picture; the layer's intensity does not change the volume. A file
with more than two channels and a known layout (5.1, 7.1) is folded to stereo
by Apple's matrix for that layout; a file with a discrete or unknown layout
plays its first two channels. There is no limiter: a loud fold-down can clip
at the device. A layer has sound only while it plays forward at 100 % (layer
speed × Master speed, within half a percent); Freeze, Scrub, Timecode and the
reverse half of Bounce are silent, so sound never follows chased timecode
([Console setup](console-setup.md#channels-that-bite)).

The engine plays interleaved LPCM audio (what Import and Transcode write)
with a sample rate of 1 Hz to 768 kHz. A movie with any other
audio track (AAC in a `.mov` put in the library folder directly, a sample
rate outside that range) plays its picture without sound: the layer's row
shows a yellow **Warning** and "plays without sound: " with the reason, and
the log says "audio track not played". The Media screen still lists the file
as playable, with its track's sample rate on the tile. Import the file again
or export it with uncompressed audio.

## The library on a second Mac

Copy the folders so every file the show uses has the same folder and file
number on both Macs; the names after the number may differ. The project does
not carry the media. For two Macs that play in step see
[Multi-server sync](multi-server.md).

## Change the library root

System › Machine › Library: type the path of another folder (`~` stands for
your home folder) and press **Apply**. The engine stops watching the old
folder, indexes the new one, and every layer looks its numbers up there at
once; a number that does not exist there reads "no file N in folder M", and
the outputs keep running. Metadata and thumbnails are cached per file, so a
library used before needs no new probing.

```mermaid
flowchart TD
  apply["Apply a new library root"] --> exists{"Does the folder exist<br>and can the engine read it?"}
  exists -- no --> make["Make it in Finder first: Apply needs an existing folder"]
  exists -- yes --> busy{"Show mode on, show locked,<br>or ingest jobs queued or running?"}
  busy -- yes --> refused["Refused: leave show mode, unlock, let the jobs finish or cancel them"]
  busy -- no --> switch["Switched at once; a large library scans for a few seconds,<br>during which show mode and new ingest jobs are refused"]
  switch --> check["Layers screen: every layer finds its number, or reads no file N in folder M"]
```

Undo and redo work on the root like on any other setting. The monitor role
does not see the path.

## What a Mac can play

All numbers are from the reference MacBook Pro M1 Pro (32 GB), release
build. "Headless" is the engine's own clock with no display; "display" is a
real output. Pass means no missed or late frame and no texture miss in a
10 or 20 s window, and for the headless runs of 2026-11-18, 19 and 21 also no
stale frame: a layer that showed an older frame on time. Those runs replace
the headless ones of 2026-10-23, which were made while a playing layer skipped
frames. The runs on the built-in display were made again on 2026-11-19 with
the same criterion; the runs on a 4K display are older and could not see a
stale frame. Every run from 2026-11-03 on had other work on the Mac (load 3
to 24, macOS 27.2), so it says what a busy Mac manages, not a show Mac.

| Content | Result |
|---|---|
| 16 layers of 1080p60 ProRes 422 HQ | Pass headless (GPU p99 9.9 ms, 2026-11-18). On the built-in display for 2 minutes: no missed or late frame in two runs, but one of them showed 101 stale frames in 7227 (2026-11-19). A later run with 69 stale frames was traced: for 1.6 s the engine was slow to read frames from the file, while decoding them was not slow; why is not known. Pass under load on the 4K display (2026-11-03) |
| 16 layers of 1080p60 HAP Q | Pass headless (2026-11-18) and on the built-in display for 2 minutes (2026-11-19) |
| 16 layers of 4K30 ProRes 422 HQ or HAP Q | Pass headless (GPU p99 14 to 15 ms, 2026-11-18); no display run |
| 4K60 ProRes 422 HQ | 5 layers pass headless, 6 show a late frame (2026-11-18); 6 pass and 7 show late frames on a quieter Mac (2026-11-19); 4 and 5 layers pass on the built-in display (2026-11-19); 4 layers pass on the 4K display under load, 7 showed late GPU frames (2026-11-03). Treat 4 as the safe number |
| 4K60 HAP Q | 6 layers pass headless, 7 show late frames (2026-11-18); on the built-in display 6 showed late frames (2026-11-19); 8 fail on GPU time under load (2026-11-03) |
| Blur and Edge on every layer at 1080p60 | 5 layers pass, ProRes or HAP Q (in a later run HAP Q held 8, 2026-11-21). Above 5 it depends on the run: 16 layers passed every time, 6 to 12 showed late frames in most runs (headless, 2026-11-19). 5 layers also pass on the built-in display. Count on 5 |
| Blur and Edge on every layer at 4K30 | 8 or 9 layers pass; 16 fail by far (headless, 2026-11-19 and 21) |
| A dissolve (Dissolve channel) | Uses a second decoder: counts as one more layer. 8 layers in permanent 2 s dissolves at 1080p60 miss no frame and show no stale frame (ProRes: 9 runs headless with the decoder warm-up, 2026-11-19 and 21; HAP Q showed none in single runs before it either). Before the warm-up most ProRes runs showed 1 to 6 stale frames at their first dissolve (26 in one): the Mac's video decoder stalls for about 60 ms, once, when the engine first holds about 1 GB of decoded ProRes frames (14 layers of 1080p, or 7 in dissolves, since a dissolve counts double; 4 of 4K, by the size of their frames). The engine now passes that mark by itself when it starts, if its library holds a ProRes movie: half a second longer to start, in which it uses 1.5 GB of memory more. A Mac with less than 16 GB is left alone and plays as before (M1 Pro). One run per codec on the built-in display showed none (2026-11-19) |

Rules of thumb:

- Use ProRes or HAP at the canvas size and frame rate. Larger content costs
  decode time and is scaled anyway.
- Keep the library on the internal disk with more than 10 % free, and switch
  Spotlight off for that volume ([Show-day checklist](show-day-checklist.md)).
  A network or removable volume fails the readiness item **Library on a local
  volume**.
- Watch **dropped** in the status bar and the GPU p99 tile under System ›
  Live metrics while you build the show
  ([System screen](screens/system.md#live-metrics)).
- Which chip the Mac has: Apple menu › About This Mac. A base M2 or M3 has
  fewer decoders than a Pro or Max chip, the base M1 has no ProRes engine and
  is not supported, and the numbers above are the M1 Pro's. The layer limit
  of 32 is the engine's, not a measurement.

Not there yet: no text layer, HAP cannot be imported, 16-bit stills become
8-bit, one stereo mix, and the other library
items in [Known limitations](reference/known-limitations.md#media-and-inputs).
