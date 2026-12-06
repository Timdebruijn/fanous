<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->

# Files, ports and the command line

Everything the engine writes, listens on or accepts from the command line,
for whoever backs up a show machine, runs a firewall, or starts a test
engine. Back to the [index](../README.md).

## Where files live

All of it is under your home folder. `FANOUS_HOME=DIR` (an absolute path)
moves every path below from `~` to `DIR`, which is how a test engine runs
next to the installed one.

### The library

| Path | What |
|---|---|
| `~/Movies/Fanous Library/` | The media library: numbered folders with numbered files. Change it under System › Machine › Library |
| `…/_incoming/` | Uploads on their way in; emptied when the ingest finishes. The folder belongs to the engine: keep nothing of your own there. At each start, a file there that no ingest job holds is moved to the Trash, for example an upload the engine stopped or crashed during. On an external volume that is the volume's own Trash: Finder shows it as the Trash, it frees no space until it is emptied, and it is not there while the volume is unplugged. Hidden files stay. Nothing is moved while the ingest queue could not be read, nor while a set-aside queue (`ingest-queue.json.corrupt-…` in Application Support, next to `ingest-queue.json`) is still there: move that file away to let the cleanup run again |
| `…/NNN_name/_originals/` | The files a transcode replaced |

### Application Support

Everything below is in `~/Library/Application Support/Fanous/` (mode 0700).

| File | What | Notes |
|---|---|---|
| `project.json` | The project: patch, layer count, Who controls, canvases, outputs, walls, presets, cues, timecode and MIDI settings, universe settings | Saved 2 s after the last change, and at once when the engine stops normally (Stop Engine, Stop Engine and Quit, Restart Engine, logout); after a crash, a force quit or a power cut the last 2 s of changes can be lost. A show-lock change is written at once. A file that does not read as a project is copied to `project.json.unreadable-<time>` and the engine runs the newest version in `versions/` that can be restored, saved over `project.json`; without space for the copy the kept name is a hard link, the same file as `project.json` until a save succeeds (do not edit `project.json` in place until then). When that save fails the damaged file stays `project.json` until a later save succeeds, and a start before that falls back again. With no such version the file is moved to that name and the engine starts with the standard patch. When the file cannot be kept aside at all, the engine saves no change to `project.json` (versions are still made). `project.json.notice` holds the readiness text until the item Project file read at start is acknowledged, also after a repair by hand ([troubleshooting](../troubleshooting.md#the-project-is-gone-after-a-restart)). A MIDI map entry written by hand without an id, and a cue without a UUID id or with one an earlier cue already has, gets an id when the project loads; the file has it from the next save on. A number in a readable file that no command would accept stays in the file; the engine ignores it where it would be used (a patch address where the fixture does not fit in the universe maps nothing, a trigger hour past 2147483647 never fires) or the command that meets it refuses |
| `versions/<time>-<name>.json` | Project versions | Automatic at every engine start (not at a start that fell back to a version), on entering show mode, every 10 minutes after a change (only when the project differs from the newest version) and before a revert; the newest 50 automatic ones are kept. Named versions never expire. See System › Project versions |
| `settings.json` | Machine settings (mode 0600) | `passwords` (hashed, per role), `sync` (interface, port, target), `oscFeedback` (fixed OSC target), `audio` (`device`: the output device's UID, absent or null for the system default; `offsetMs`: sound against picture, −200 to +200 ms, positive plays the sound later, for a projector or LED processor that delays the picture; both set on Outputs › Audio, or read at start), `watchdog` (`exitAfterSeconds`: see below; set on System › Machine › Watchdog, or read at start). Unknown fields are kept. The engine rewrites it; see the hand-edit rule below |
| `shell-token` | The app window's programmer token (mode 0600) | 64 hex characters, made at first start. The app opens the UI with it, so the window is always programmer |
| `install-uuid` | This install's identity | The CITP server id and the sync machine id |
| `engine.lock` | One engine per user | Holds the engine's pid; a second `fanousd` refuses to start |
| `show-state.json`, `restart-pending` | Show mode across a crash or restart | The first is written every 30 s while show mode is on, when the current cue or the values the cues hold change (a cue fires, the cue list is edited), and, looked at once a second, when the values the UI, OSC and MIDI set or the layers' playback positions changed: show mode resumes, on that cue (or, when the project no longer has it, the nearest cue numbered before it) with those values, the UI, OSC and MIDI values and each layer's clip at its frame, when the engine starts within two hours of the last write, after a crash, a Force Quit or a power cut (an ordinary quit of `fanousd` leaves show mode); an older file, and one that does not read (cut off by a crash in the middle of a write), is ignored and removed ("stale show state ignored", "unreadable show state ignored" in the log); a planned Restart or Shut Down of the Mac removes it. The second is written by the app right before Engine › Restart Engine and honoured for 60 s. |
| `display-modes.json` | The display modes to put back after show mode | Only while modes are switched |
| `ingest-queue.json` | The ingest queue | Survives an engine restart; done jobs leave the list after a minute |
| `ingest-queue.json.corrupt-<time>` | An ingest queue the engine could not read, set aside | Its jobs are not restored. While one is here, the start leaves `_incoming/` as it is; move it away once its uploads are dealt with |
| `cache/library-index.json`, `cache/thumbnails/*.jpg` | Media metadata and thumbnails | Keyed by path, size and modification time; a changed file is probed again, and after an update that rewords the reasons so is every file that is not playable, once. Written every 200 files or 2 s while files are read and when the engine stops, not in show mode; entries and thumbnails of files that left the library are removed |
| `tls/` | The engine's certificate and `fingerprint.sha256` | An ad-hoc build keeps the private key here (mode 0600); a signed build keeps it in the keychain. `fanousd reset-tls` makes a new one |

### Logs

| Path | What | Notes |
|---|---|---|
| `~/Library/Logs/Fanous/fanousd.log` | The engine log | Rotated once to `fanousd.log.1` when it passes 10 MB. System › Logs shows and downloads the current file only |

**Editing `settings.json` by hand.** The engine reads it at start and rewrites
it whenever a password, the sync settings, the audio output or the watchdog is
saved, keeping fields it does not know. A record you add while the engine runs
takes effect at the next such save or at the next start, and the file wins
then: an editor that saves an older copy brings old records back. If
`passwords` is not an object, or the file nests arrays and objects deeper than
64 levels, those saves are refused until you fix it; a single unreadable record
keeps the passwords in
use until the next start, which would leave every role open. A hand edit of
`audio` takes effect at the next engine start; Outputs › Audio applies at once.

```json
{
  "passwords": { "programmer": { "salt": "…", "hash": "…", "iterations": 600000 } },
  "sync": { "interface": "any", "port": 8002, "target": "broadcast" },
  "oscFeedback": { "host": "192.168.1.20", "port": 9000, "prefix": "/fanous/cue" },
  "watchdog": { "exitAfterSeconds": 30 }
}
```

**Backing up a show.** Copy `project.json`, `versions/` and `settings.json`
(passwords, sync, OSC feedback and the audio offset), and the library: the project and the
console only know folder and file numbers, so the spare Mac needs a library
with the same numbers. The files are written whole, so a copy while the
engine runs is safe. Do not copy `install-uuid` to another Mac (two Macs
with one id ignore each other's sync packets), nor `engine.lock`,
`show-state.json` or `shell-token` (the app window's programmer credential).
A restored Mac makes a new certificate, so every iPad warns once again.

### The watchdog

While the engine runs it logs a warning when its frame loop or its control
queue has not moved for 2 seconds, again every 10 seconds while it stays
stuck, and once when it moves again ([the picture is
frozen](../troubleshooting.md#the-picture-is-frozen)). It watches for a
stuck engine, not an idle one: an engine that nobody sends anything does
not trip it. The frame loop is watched from its first frame on, and not
while outputs are rebound or the canvases change. It does nothing else
unless a bound is set, on System › Machine › **Watchdog** (Off, 30 s,
1 min, 2 min or 5 min; applies at once, programmer, not under the show
lock; in show mode it can only be turned off, which the log records as
`watchdog turned off in show mode`; Off holds until the engine starts again
even when `settings.json` cannot be written, with the error shown) or as `watchdog.exitAfterSeconds` in `settings.json`
(5 to 3600 seconds, read at start; another value is ignored with a warning
in the log): then a loop stuck that long ends the engine, like a crash. A
bound chosen while a stall has already lasted longer ends the engine at the
next look, within half a second. The log then ends with the warnings and
the line `fanousd watchdog: the frame loop has not moved for 30 s: abort`
(or `the control queue`; the number is how long it was stuck, at least the
bound; this line has no time stamp), and macOS keeps a crash report of
`fanousd` in `~/Library/Logs/DiagnosticReports`. macOS starts the engine
again at once, or 10 seconds after its last start if it had run for less
than that. What comes back is what comes back after a crash: in show mode,
show mode itself, the current cue, the values the cues and the UI, OSC and
MIDI held, and each clip at most a second back (a layer that chases
timecode or follows sync follows its clock) ([what comes
back](../show-day-checklist.md#what-comes-back-after-the-engine-stops));
outside show mode nothing of the running show is restored: no cue is
current and clips start again from their in point. Not back: changes made
in the last 2 seconds before the autosave, the console's values until its
next packet, the iPad logins and the acknowledgements of readiness items.
A long but healthy hold of the control queue counts as
a stall too: loading a big project or restoring a version holds it, and the
warning lines during such a load show how long. Set the bound well above
the longest of those on your machine; 30 seconds or more, since a stall
shorter than that is better waited out than turned into a restart.

## Ports

| Direction | Port | For | Disabled by |
|---|---|---|---|
| in | UDP 6454 | Art-Net (ArtDmx in; ArtPoll is answered with an ArtPollReply naming the patched port-addresses) | `--no-network` |
| out | UDP to the poller, from 6454 | The ArtPollReply | `--no-network` |
| in | UDP 5568 | sACN, multicast joined per patched universe; the port is shared with other receivers on the Mac | `--no-network`, or another program holding the port exclusively |
| in | UDP 8000 and TCP 8000 | OSC (TCP with SLIP framing) | `--no-network` |
| out | UDP to each subscriber's port and the fixed target | OSC feedback, bundles of at most 1200 bytes | `--no-network` |
| in | TCP 8443 | The web UI: HTTPS and the WebSocket | `--port` changes it for a hand-started engine; the installed engine and the app window always use 8443 |
| out | UDP 5353 (macOS, not `fanousd`) | Bonjour and the `.local` name; across VLANs use the address, or an mDNS reflector | |
| in and out | UDP 8002 | Multi-server sync, only with several Macs; System › Sync changes it | `--no-network` (another port still works, on 127.0.0.1; keeping it clear of the port the installed engine uses is up to you) |
| out | UDP 4809 to 224.0.0.180 and 239.224.0.180 | CITP announcements every 5 s, TTL 1 (same subnet) | `--no-network` |
| in | TCP, a port the system picks | CITP/MSEX for consoles; shown on the CITP line of System › Network | `--no-network` |
| out | Bonjour | `_fanous._tcp` and `_https._tcp` with the port | `--no-network` |
| out | Syphon directory | "Fanous – Canvas" announced to the Syphon apps on this Mac | `--no-network` |

A firewall on the Mac (Little Snitch, the macOS firewall) must allow `fanousd`
on the rows you use. The Mac and the console must be on the same subnet for
Art-Net broadcast, sACN multicast and CITP; unicast Art-Net or sACN to the
Mac's address works across subnets.

Connection limits on TCP 8443 and the CITP port (B269):

| Limit | 8443 (web UI) | CITP |
|---|---|---|
| Open connections per IP address | 64; this Mac (127.0.0.1) is not counted, so the app window and `/healthz` are never refused | 8 |
| A request that stops arriving, a connection idle between requests, or a response the device stops taking (counted while the engine waits on the device, not while it works) | closed after 30 s; the TLS handshake has its own 30 s from connecting | a console that holds half a message, or stops taking what is sent to it, is closed after 30 s |
| A WebSocket | `hello` within 10 s of connecting; then the engine pings every 15 s and closes a socket that sent nothing, not even the answer, for 45 s | — |
| A message | A WebSocket frame or message: 4 KiB before `hello`, 64 KiB for the monitor role, 4 MiB for operator and programmer; all connections together hold at most 64 MiB of unfinished messages ([API](api.md#revisions-and-reconnecting)) | 1 MiB |

A browser answers the pings by itself, so a UI left open on a screen nobody
touches stays connected. A connection past the limit is closed at once, the
log says so and `/metrics` counts it under `refusedConnections` (see [troubleshooting](../troubleshooting.md#an-ipad-or-browser-is-refused-or-dropped)).

## The engine on the command line

The app starts the engine for you. The command line is for a test engine next
to the installed one, for exports, and for the certificate.

```
fanousd [--port N] [--web-root PATH] [--foreground] [--no-network] [--scene FILE]
fanousd --version
fanousd channel-map            print docs/channel-map.md
fanousd gdtf FILE              write the GDTF fixture file
fanousd reset-tls              delete the TLS key and certificate; a new one is made at the next start
fanousd protocol-dts           print the WebSocket message and command types (TypeScript)
fanousd ingest DIR OUT.mov [--fps N] [--codec prores4444|prores422hq|prores422|hap|hapalpha|hapq|hapalphaonly]
                               convert an image sequence to a movie (25 fps and ProRes 4444 by default)
```

| Flag or variable | Does |
|---|---|
| `--port N` | HTTPS port, default 8443 |
| `--web-root PATH` | The built web UI; otherwise `FANOUS_WEB_ROOT`, then the app bundle's copy, then a `web/dist` next to the source |
| `--foreground` | Accepted for scripts; the engine runs attached to the terminal either way when started by hand |
| `--no-network` | No Art-Net, sACN, OSC, CITP or Bonjour; HTTPS on 127.0.0.1 only; sync only on a port other than 8002 named in `settings.json`, on 127.0.0.1 (one that differs from the installed engine's port, if that was changed, is up to you); the Syphon canvas is not announced, so no other app (and no other engine) can list it. For tests and a second engine on one Mac |
| `--scene FILE` | A JSON scene whose canvas size, frame rate, layer count, media, Who controls and library win over the project for this run (developers; see `docs/DEVELOPMENT.md`) |
| `FANOUS_HOME=DIR` | Every path above under `DIR` instead of `~` (an absolute path; set but empty or relative, the engine, `reset-tls` and `protocol-dts` do not start and say why, while `channel-map`, `gdtf` and `ingest` still run) |
| `FANOUS_LOG=debug` | Debug logging; in show mode warnings and errors only, as without it |

Exit codes: 0 after SIGTERM or SIGINT, 64 for a wrong argument, 75 when
another engine of this user already runs ("fanousd is already running
(pid n): one engine per user", on stderr and in the unified log under
`org.fanous`, not in the running engine's log file), 1 when the engine cannot start or an export or ingest fails.

## Service and process names

| Name | What |
|---|---|
| `Fanous.app` | The app bundle; the engine is the helper `Fanous.app/Contents/Helpers/FanousEngine.app/Contents/MacOS/fanousd` (bundle id `org.fanous.engine`), the program a firewall or filter rule must name. From the terminal, with the engine stopped: `/Applications/Fanous.app/Contents/Helpers/FanousEngine.app/Contents/MacOS/fanousd reset-tls` |
| `org.fanous.engine` | The LaunchAgent the app registers; listed under System Settings › General › Login Items & Extensions as "Fanous" |
| `org.fanous.app` | The app's preference domain (`defaults delete org.fanous.app KeepEngineOnQuit` brings the quit question back) |
| `org.fanous` | The subsystem to search for in Console.app |
| "Fanous Engine" | How macOS names the engine in a Camera, Microphone or Screen Recording prompt; listed as "Fanous" in System Settings |

## Web addresses

| Address | What |
|---|---|
| `https://<mac-name>.local:8443/` | The UI. The exact host name and the addresses are under System › Network |
| `https://127.0.0.1:8443/healthz` | `{"status":"ok","version":…,"uptimeSeconds":…,"chip":…}` when the engine answers; no login needed |
| `https://…:8443/api/channel-map.md` | The channel map the Patch screen's **Channel map** opens |

The OSC address space is in [OSC reference](osc.md); the HTTP endpoints, the
roles and the WebSocket protocol for integrators are in [REST and WebSocket API](api.md).
