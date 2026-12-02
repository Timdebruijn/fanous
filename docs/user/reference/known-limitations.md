<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->

# Known limitations

What this version of Fanous does not do, or has not been tested on, in plain
words, for anyone deciding what to rely on for a show. Each row names its
entry in [BACKLOG.md](../../BACKLOG.md), which has the technical detail and
the state; a dash means the behaviour is intended or has no entry. The pages
of the guide repeat the rows that matter for their topic in one sentence and
link here. Back to the [index](../README.md).

## Consoles and protocols

| Limitation | Backlog |
|---|---|
| The GDTF file has not been imported into a real grandMA3, Eos or MagicQ yet. If the import fails, build the fixture by hand from the [channel map](../../channel-map.md). | B7 |
| No real console has talked to Fanous over CITP/MSEX yet; it is tested against captured packets. | B40 |
| Over CITP, streams and thumbnails come at a fixed size (Canvas 1 at 640 pixels wide, each layer at 160, thumbnails as stored) whatever size the console asks for. | B41 |
| No NDI. The grandMA3 and Eos manuals document no CITP, so they probably get no thumbnails or preview of Fanous on the desk. | B74 |
| Only GDTF: no grandMA2 XML, MagicQ head file, Avolites personality, Eos library request or Onyx fixture. Eos's GDTF import creates no media or model list. | B77 |
| Fanous answers ArtPoll, but has no registered Art-Net OEM code yet. | B13 |
| A loss of OSC messages sent back to back was seen once and never reproduced. If a controller's bursts seem partly lost, leave about 50 ms between messages and report it. | B30 |
| When an OSC sender starts sending (or a controller sends from a new port) at the moment another new sender is being taken in, a few messages that arrive in that moment (one to five in tests) can run ahead of messages sent before them, a cue command included, and "Last received" lists them in that order. In tests on one Mac under heavy load this happened in 11 of 181 such starts; a lone new sender and a sender that had already sent kept their order every time (200 tries each), which is a test result, not a guarantee. Set each controller to send from one fixed port, and do not start two senders at the same instant. A sender that has been silent for two minutes counts as new again when it resumes. | B252 |
| Art-Net and OSC forget a sender (address and port) that has been silent for two minutes; its next message is taken in as from a new sender. A message that arrives in the very moment its sender is forgotten (microseconds to milliseconds, once every 30 s) is lost: a Go from a tablet that was silent for two minutes can need a second press. Each keeps about 1024 senders at once: above that the one silent longest goes, but never one that sent in the last 5 seconds, so a burst of new senders (a controller that sends every message from a new port) runs over that number rather than lose a message. Never more than 4096: above that the one silent longest goes at once, and in a flood of new source ports a message can be lost. A controller's port that is subscribed to OSC feedback is kept while the subscription lives. | B268 |
| Fanous holds at most 256 universes at once. Patched universes and universes with settings always get in, so the limit only bites on universes nobody patched or set up. Past it, such a universe is missing from the Patch screen's "heard, nothing patched" rows and the DMX monitor shows nothing for it; the Patch screen's Universes panel says "256-universe limit: …" under its heading for a minute after the last one, and the log says "DMX limits reached" once a minute while it lasts. Patching the universe by its number lets it in. While Fanous holds 256, an unpatched universe silent past its loss timeout is forgotten, also one open in the DMX monitor. Per universe it tracks 16 sACN sources: a new one with a higher priority than the lowest takes its place, never the one in control's; with 16 at the top priority a 17th at that priority is ignored. Per Art-Net universe it tracks two senders (in control and standby, or the two of a merge); a third is ignored ("packets of a third Art-Net sender ignored" in that line) until one of the two has left. After the first 512 "DMX receiving" lines the log adds one about every 15 seconds; in show mode it writes none (warnings and errors only). sACN universes outside 1–63999 are ignored. | B271 |
| Two Art-Net consoles on one universe are not merged unless the universe is set to merge them (HTP or LTP, not safe for a main and a backup), and Art-Net ranks no sender: the first heard after the engine starts, or after the universe's protocol changes, is in control, and with both streaming that is whichever packet arrives first. The other is a standby until the owner has been silent for Signal lost after, at least 4.5 s, or until it sends AcCancelMerge; there is no hand-back. Whether a given console sends AcCancelMerge when it takes over was not checked with a real desk. A console that changes its physical input number counts as a new sender. In the "First in control, second standby" setting, while both send, the universe's pill stays green and reads "2 senders". | B306 |
| Fanous does not send an ArtPollReply by itself when two Art-Net senders start merging on a universe (the standard asks for that when a console's ArtPoll requests it); the next ArtPoll shows it. | B502 |
| sACN sources at the same priority on a universe set to Highest wins go to the latest packet, so two consoles at one priority flicker. Give the main a higher priority than the backup, or set the universe to Merge equal (HTP). | B306 |
| Who controls applies to the whole project, not per layer. | — |

## Show control

| Limitation | Backlog |
|---|---|
| No MIDI output: no controller lights, no MSC replies. Cues cannot be recorded from MIDI. MIDI ranges (low and high of a mapping) can only be set with the `midi.map.set` command. | B36, DESIGN §15.4 |
| MIDI and MSC are tested with injected messages and a virtual source, not with a real controller. | — |
| Timecode chase is tested with generated LTC and simulated MTC, not with real hardware, not at 29.97 drop frame and not over long runs. | B44 |
| A cue's timecode trigger fires only when the clock advances by less than 5 seconds at a time: a jump forward of 5 s or more fires nothing in between. A jump back arms the triggers again. | — |
| Cue fades are measured up to the engine's published state (first step 1.2 to 1.4 ms, full after about 1 s for a 1 s fade), not up to the photons on the screen. | B43 |
| The OSC feedback target for a controller that cannot subscribe can only be set in `settings.json`, not on the System screen. OSC listens on port 8000 on every interface; neither can be changed. | — |
| The OSC panel's address list shows `/fanous/cue/goto` with `i` although any number works. | — |
| A sync slave that gets no packets while its master is in Bounce stays at the frame where the master turns until the next packet arrives; in a loop it runs on, and in a once mode it holds, inside the master's In and Out points. | B426 |
| A slave layer's freewheel before it reads lost is 2 s and cannot be changed. Two Macs with the same machine id (a cloned install) still ignore each other's packets: System › Sync shows a red "*n* with this machine id", the readiness item Sync machine id not shared warns and both name the sender; delete `install-uuid` on one Mac ([Multi-server sync](../multi-server.md#when-the-slave-does-not-follow)). | — |

## Media and inputs

| Limitation | Backlog |
|---|---|
| No text layer: no user text, countdown or subtitles. The clock and the test card draw digits only. | B75 |
| HAP files cannot be imported or transcoded (macOS cannot decode them): copy them into the library with Finder. HAP Q Alpha cannot be written; alpha sources go to HAP Alpha or ProRes 4444. | B20, B16 |
| 16-bit stills become 8-bit. | B10 |
| A Rec.601 (SD) file played directly is read as Rec.709; transcoding it fixes the colours. A 601 camera is read as 709 too. | B21 |
| A container macOS cannot open (`.webm`, `.mkv`, `.mxf`, `.wmv`, `.flv`, `.ogv`, `.asf`, `.f4v`, `.divx`) is listed as **unreadable** and cannot be transcoded: convert it on another machine. | — |
| A transcode to HAP refuses a movie or image sequence whose width or height is not a multiple of 4 (854 × 480, 1366 × 768): pick ProRes 422 HQ for it. A HAP file of such a size from another tool plays. | — |
| A thumbnail of a packed 4:2:2 movie (v210, yuvs) may draw at half width. | B149 |
| A UVC webcam (Logitech C920, Brio) may stay at its driver's default format, for example 640 × 480 on a larger canvas. Capture cards follow their input. | B131 |
| Blackmagic DeckLink and AJA cards do not appear: they need their own SDK, which is planned for the Pro build. Windows of other apps (folder 0, files 29 to 32) are reserved but not available. | B73 |
| Audio plays in one stereo mix on one output device (Outputs › Audio): no output routing per layer. When the output device is unplugged, the default device switches, or the device changes its sample rate while sound plays, the sound stops for about a second while the engine opens the output again (a chosen device that is gone stays silent until it is back); until 2026-12-01 such a stop left the sound off for the rest of a show in show mode. Not yet checked with real hardware. The device's latency is compensated as the device reports it; a projector's own picture delay is not measured: set the Offset on Outputs › Audio after a clap check. Because the sound leaves with the picture, the part of every start or retrigger by which the output's latency exceeds the picture's own lead is not heard: about 11 ms on MacBook Pro speakers at 60 Hz, 100 ms or more on Bluetooth, seconds if an AirPlay device reports its full latency. With a positive `audio.offsetMs`, the new start of a retrigger, or of a cut fired during a dissolve, loses its first few milliseconds, and a file cut away within about the offset less 11 ms of its start is not heard at all. | B4, B76 |
| A correction of drift between sound and picture (beyond 20 ms) plays the sound about 0.6 % faster or slower (about 10 cents) for 3 to 17 s, until it is back on the picture; it has not been listened to. Beyond 100 ms the sound restarts at the picture's place instead (a short gap). | — |
| A movie whose audio track has a sample rate outside 1 Hz–768 kHz does not open on a layer at all, picture included: transcode it. | B471 |
| A file can be listed as **unreadable** although it is fine ("the engine stopped twice while reading it"). This happens when the engine stopped twice in a row (a crash, a Force Quit, a kill, a power cut, or macOS ending an engine stop that took too long) while a layer was opening the file or decoding its first frames, or while one of its frames hung, for example on a network volume that went away. It also happens when a crash that has nothing to do with the file falls in the first few tenths of a second after a layer selects it (up to five seconds for a file that is slow to start) (a console's DMX or show mode selects the same files at every start). Re-save or replace the file and it is read again: the listing holds until the file's name, date or size changes, so a copy under the same name that keeps its date and size does not clear it. | — |
| A movie's sound that stops coming from a hung volume does not mark the file, so a Force Quit in that state is not counted against it. Only the picture's open and a picture frame that takes over a second are counted. Move the file to a local disk. | — |
| A copy into a numbered folder that stalls for more than 2 seconds (a slow network share), or that fills a file of its final size without changing its date until the end, can show the file as **unreadable**, or playable with the wrong length, until the copy ends; it is read again then. | B518 |
| A crash or power cut while a thumbnail is being written can leave a cut-off thumbnail, shown on the Media and Layers screens and over CITP until the file changes. | B470 |
| Audio plays only forward at 100 % speed (layer speed × Master speed); at any other speed, and in Freeze, Scrub and Timecode, the layer is silent. A looping clip whose audio is shorter than its video has a short gap at the loop; the first moment after a long pause can be silent. | B3 |

## Outputs and mapping

| Limitation | Backlog |
|---|---|
| Hot-plugging a display is checked with one external display; with two or more it rests on unit tests. Test it on your machine before the show. | B34 |
| Output frames are paced by the engine's own clock at the canvas rate, not locked to the display's refresh. A display whose refresh is not a whole multiple of the canvas rate (50 Hz or 24 Hz for a 60 fps canvas) judders; match the canvas frame rate to the display. Even with matching rates the two clocks drift, so a frame is repeated or skipped now and then; how often is not measured. Displays are not locked to each other: two projectors can show frames up to one refresh apart. | B58 |
| In the 8-hour soak on the M1 Pro, about one frame in 340 000 was presented one refresh late. | B52 |
| Dithering is a simple noise function; report banding on a projector. | B34 |
| No per-output Syphon, no Syphon for canvases other than Canvas 1, no frame rate per canvas, no 10-bit output. | B59 |
| Console control (the Output and Keystone fixtures: intensity, blackout, test pattern, Raw, presets and glides) covers outputs 1 to 8; outputs 9 and up are driven from the UI only, and **Hold to compare** reaches outputs 1 to 8 too. The outputs of one projector wall need the same pixel size. | — |
| The black lift and the black offset scale with the output's intensity (the Output fixture and the Intensity field), while the projectors' own black does not: a dimmed output shows its seams again. Tune them at 100 % and dim with the Master or the layers. | — |
| Colour gain, black lift and black offset assume a gamma-2.2 projector; there is no per-output gamma for them. | — |
| A permanent dissolve on layers that also run Blur and Edge needs more memory than the compositor's documented budget: 16 such layers at 1080p60 showed texture misses. | B148 |
| While the engine is down (a restart, a crash) the output displays show the Mac's desktop: the engine's windows are gone and nothing covers the displays until it binds them again. Make that desktop black ([Show-day checklist](../show-day-checklist.md#mac-settings-once-per-show-machine)). | B327 |

## Show mode and the machine

| Limitation | Backlog |
|---|---|
| In show mode the log holds warnings and errors only: info lines a later look at the show may want (a new DMX source, a client that joined) are not written; the end of every warning or error is ([Logs](../troubleshooting.md#logs)). | — |
| Readiness probes for Spotlight, automatic updates and Time Machine read macOS tools; when the output changes they show **manual** and you check by hand. Focus (Do Not Disturb) is always manual. | B38 |
| **Spotlight indexing off for the library volume** reads the volume's indexing switch only: macOS lets only an administrator read Spotlight Privacy, so a library folder added there still fails the item. Turn indexing off for the volume, or acknowledge. | — |
| A port held by another program (the web UI's 8443) is only logged ("HTTPS listener failed; trying again"): the engine keeps running without that listener until the port is free, and with 8443 taken only the app's Engine menu ("Engine running (pid n) but not answering on port 8443") and a dialog ("The engine runs but does not answer") say so; the UI itself cannot load. A second engine started by hand refuses on the terminal only, not in the log. | B183 |
| After a crash or Restart Engine in show mode a clip plays on from the frame it showed at the last write of the show-mode state, up to a second before the stop, and the time the engine was down is not made up. A file replaced by another of the same length under the same number resumes at that frame too, and a Bounce clip resumes moving forward. | — |
| Logins do not survive an engine restart: every iPad logs in again (it says "Logged out" when it came back with a lower role). | — |
| There is one project per machine: versions of it can be restored, but there are no project bundles to open or switch between, and no diff between two versions. | — |
| The layer limit is 32 on every Mac: the engine's ceiling, not a measurement of this Mac. What a Mac plays without dropping frames can be far lower, at 4K for example. | B145 |
| Everything measured was measured on one MacBook Pro M1 Pro. Other Apple Silicon chips are expectations. The layer counts were measured again on 2026-11-18 without a display and on 2026-11-19 on the built-in display, both with other work on the Mac; the runs on a 4K display are older. | B49 |
| A first install on a clean Mac account has not been tested; the notarized build was checked on a developer Mac. | B50 |
| Not supported at all: Intel Macs, Windows, Linux. | — |

## The web UI and security

| Limitation | Backlog |
|---|---|
| A few addresses need no login whatever passwords are set: `/healthz`, `/metrics`, `/api/metrics`, `/api/live` (DMX senders and every fixture value), `/api/patch`, `/api/gdtf`, `/api/session`, `/api/library` (paths only, no root, below operator), `/api/login` and `/api/logout`, the channel map and the thumbnails. Keep the Mac on the show network, not on a guest network. | B160 |
| OSC has no passwords. | — |
| An address may hold 64 connections to the web UI and 8 CITP connections; devices behind one address (NAT, a VPN, a reverse proxy) share that. An iPad that sleeps or leaves the Wi-Fi is dropped after 45 s and reconnects when it is back. A download slower than about 9 KB/s (256 KB in 30 s) is cut off. The engine's ping waits behind what is already queued for that WebSocket and is not queued at all above its 1 MiB limit, so a UI on a weak link still draining a preview backlog at under about 6 KB/s gets no ping for 45 s and is closed as "client silent" (the floor holds for an open UI with a preview too). A WebSocket client of your own must keep reading: libraries answer pings only while the program reads, so a script that only sends, or stops reading, is closed after 45 s. A console that dies without closing its CITP session is found only once the engine's sends to it back up, minutes later with few layers. | B269 |
| The engine keeps at most 4 H.264 preview encoders and 8 preview streams in all, across every browser; one browser with previews of 7 different targets or sizes open puts every other browser's new preview on a shared stream (often the canvas) or on "no preview". A refused preview does not come back by itself: open the screen again once another preview is closed. | B301 |
| The engine's certificate is self-signed, so every browser warns once; confirm it against the fingerprint under System › Network. | — |
