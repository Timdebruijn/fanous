<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->

# Development

Building, protocols, endpoints and internals. The user guide is in
[`user/`](user/README.md), with the integrator references
[`user/reference/api.md`](user/reference/api.md) and
[`user/reference/osc.md`](user/reference/osc.md). Design: [`DESIGN.md`](DESIGN.md),
the decisions in [`adr/`](adr/README.md), the mapping proposal
[`mapping-ux.md`](mapping-ux.md), the 3D pixel-mapping note
[`pixelmap-3d.md`](pixelmap-3d.md), the competitor matrix
[`feature-gaps.md`](feature-gaps.md) and the chip table [`hardware.md`](hardware.md).


Requirements: Apple Silicon Mac with a ProRes engine, macOS 26+, Swift 6.2.3+
(Command Line Tools are enough: the Metal shaders are compiled at engine start
from source), Node 26 for the web UI. The "Supported hardware" readiness item
goes by the chip name (only `Apple M1` fails); CI's VM reports `Apple M1
(Virtual)` and passes. Do not probe VideoToolbox at engine start: one CI run
with `VTIsHardwareDecodeSupported` there stalled every engine after the first
(B144).

```bash
swift build                      # engine, shell, core
scripts/test.sh                  # every test, engine included (CI's Core job: --filter FanousCoreTests; --hosted: the suites a hosted runner can run)
scripts/check-mallocs.sh         # §4.6 zero-malloc rule, release build (before merging compositor changes)
TSAN_OPTIONS=halt_on_error=0 swift test --sanitize=thread --filter ReferenceSwap   # B273: a swap while a render or feed thread reads; must report no race (before merging a change to a value another thread reads; CI's tsan job runs the hosted ReferenceSwapTests and TripleBufferTests on every push to main)
(cd web && npm install && npm run build)   # web UI → web/dist
.build/debug/fanousd --foreground        # https://127.0.0.1:8443 (self-signed; fingerprint in the log)
swift run FanousShell          # native shell; starts fanousd as a child in development
scripts/bundle.sh                # dist/Fanous.app (ad-hoc signed; CODESIGN_IDENTITY=… for Developer ID)
```

An isolated engine (tests, a second engine next to a running one):
`FANOUS_HOME=DIR` (an absolute path; set but empty or relative, every process
that reads a path from it stops at that first read, before it touches a file,
exit status 64: the engine, `fanousd reset-tls` and `protocol-dts`,
`fanous-bench`, the shell app and a test process; `channel-map`, `gdtf` and
`ingest` read none and still run) puts everything the engine keeps under `DIR`
instead of the home directory (`DIR/Library/Application Support/Fanous`,
`DIR/Library/Logs/Fanous`, the TLS identity, the cache and the default library
`DIR/Movies/Fanous Library`); a keychain-stored TLS key gets a tag of its own
(`org.fanous.tls@DIR`), so `FANOUS_HOME=DIR fanousd reset-tls` never touches the
real install's key. `--no-network` leaves out Art-Net (6454), sACN (5568),
OSC (8000), CITP and Bonjour, binds HTTPS to 127.0.0.1 only and keeps off the
default sync port 8002, which the installed engine owns: no socket on it and no
packet to it (B337). The rule knows 8002, not the port the installed engine was
set to: a sync port you name in `settings.json` is yours to keep clear of it. It
also keeps the "Fanous – Canvas" Syphon server out of the Mac-wide Syphon
directory, so the installed engine gives it no number in folder 0, 150–169
(B340). A fresh home has every role open:

```bash
FANOUS_HOME=$(mktemp -d) .build/debug/fanousd --foreground --no-network --port 18443
```

`scripts/test.sh` runs the suite the same way: it sets `FANOUS_HOME` to a fresh
temporary directory and removes it afterwards, so a test engine never writes the
real install's files (B240, B260). A `FANOUS_HOME` already set is kept, and
not removed; an empty one is replaced like an unset one, and a relative one
ends the test process at the first test that reads a path from it (exit status
64, so `swift test` fails).

Give a test instance its own library root. Two engines on one root (a test
instance started from a copied `project.json` keeps that project's
`library.root`) each move the other's uploads in `_incoming/` to the Trash at
start (B158).

Swift Testing runs every test on the cooperative pool, one thread per core (three
on a hosted runner). A test that blocks (a `recv` with a timeout, a semaphore, a
gate) or computes for more than a fraction of a second without suspending runs
off the pool with `@Test(.offPool)` (`Tests/FanousEngineTests/TestSupport.swift`),
or three of them stall every other test's `waitUntil` past its deadline (B353).
Its limits: a `@MainActor` test runs on the main thread whatever the trait says;
a `Task {}` started in the body goes back to the pool (task-locals reach it); off
the pool frees a pool thread, not CPU, so a heavy test is better made cheaper
(a smaller injected limit, fewer packets that still cross the cap). The trait
lives in the engine test target only: the Core run takes about a second and its
heaviest test (`aSelfCrossingPathFeathersOnlyAtTheFilledRegionsEdge`, 0.7 s) does
not justify a copy. A `waitUntil` that held only after more than half its
deadline prints a "waitUntil margin" line (with its polls and the time it ended): on
CI, grep the log for it. A margin line with few polls (2 to 4 where hundreds were
due) is not a slow condition but a waiter that was not resumed. On this Mac such
lines were a stretch of 90 to 180 waits ending together about 10 s into a full run (B556).
The late waits are gone with the cap below and stayed with `.offPool` on the longest
tests (measured); the stack samples fit continuations queueing behind tests not yet
started. `scripts/test.sh` caps the tests in flight at the core count through
`SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH` (`FANOUS_TEST_WIDTH` overrides): no
margin lines in seven runs, and no slower (51 to 54 s at width 10 in five of six
runs, 66 s in the sampled one; 45 to 135 s uncapped). A new test that waits needs
nothing more locally; when margin lines with few polls come back, look at how many
tests start at once before looking at any single test.
`scripts/test.sh` ends with the ten slowest tests and the run's median duration,
the queue wait every duration includes. To see the stall on this Mac, run it with
`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` (a pool one thread wide).
`scripts/test.sh --hosted` (CI) runs the tests one at a time: on a 3-core runner
a parallel run's polls waited behind every test queued at the start, up to
9.96 s of a 10 s deadline (B353).

Multi-server sync on one Mac (DESIGN.md §23): two such engines, each with its
own sync port in `settings.json` and the other's port as a unicast target (a
unicast datagram reaches only one of two sockets sharing a port, and
`--no-network` sends to 127.0.0.1 only and never uses port 8002), the same
file as folder 1 file 1:

```bash
for e in A:48802:48812 B:48812:48802; do
  IFS=: read name port peer <<< "$e"
  mkdir -p "/tmp/sync/$name/Library/Application Support/Fanous"
  echo "{\"sync\": {\"port\": $port, \"target\": \"127.0.0.1:$peer\"}}" > "/tmp/sync/$name/Library/Application Support/Fanous/settings.json"
done
echo '{"layerCount": 2, "policy": "ltp", "audio": false, "syphonOutput": false,
 "media": [{"folder": 1, "file": 1, "path": "/path/clip.mov"}]}' > /tmp/sync/scene.json
FANOUS_HOME=/tmp/sync/A .build/debug/fanousd --foreground --no-network --port 48443 --scene /tmp/sync/scene.json &
FANOUS_HOME=/tmp/sync/B .build/debug/fanousd --foreground --no-network --port 48444 --scene /tmp/sync/scene.json &
```

Then on both engines (UI or `cmd` over the WebSocket, `fixture.set` on
`Layer 1`): intensity full, folder 1, file 1; Sync raw 10 (master group 1) on
A and 90 (slave group 1) on B. B's live document shows
`layers[0].sync = {role: "slave", state: "locked", offsetMs, master}` and
`sync.packetsIn` counting at the tick rate; Sync off on A turns B to
`freewheel`, then `lost` after 2 s. `/metrics` › `sync` has the packet totals.

Browser end-to-end tests (`web/e2e/`, Playwright with Chromium) run the built
UI against such an engine, one engine per test on a free port with a fresh
temporary `FANOUS_HOME`, opened as the shell does (`?token=` from that home, so
programmer). A page error, console error, refused command or refused stream
fails, except the error that ends a stream whose canvas was removed. Each home
holds `fanousd.pid`; the next run kills engines an aborted run left behind. The
tests need `.build/debug/fanousd` and `web/dist` (or `FANOUSD=/path/to/fanousd`):

```bash
swift build
cd web && npm run build
npx playwright install chromium   # once
npm run e2e                       # npx playwright test --headed / --ui to watch
```

CI runs them in the `e2e` job on macOS. No job runs for a change to `docs/` or
Markdown alone (except `docs/channel-map.md`) or for a draft pull request (mark it
ready to get its run). On a failure the traces and engine
logs are uploaded as the `e2e-results` artifact. To see the preview tests as
CI's slow VideoToolbox does (B98): `CI=1 E2E_SLOW_DECODER=6000 npm run e2e`
delays every `VideoDecoder.isConfigSupported` by 6 s (past the browser's 5 s
JPEG fallback), `CI=1 E2E_FAILING_DECODER=1 npm run e2e -- -g preview` makes
each decoder fail after its first picture; `CI=1` gives the CI timeouts and
skips.

Protocol fixtures: `scripts/capture-dmx.py artnet|sacn|osc <name>` records
real console packets into `Tests/Fixtures/captures/` (stop `fanousd` first;
see the README there). `fanousd channel-map` prints the DMX channel map,
`fanousd gdtf FILE` writes the GDTF fixture file; `scripts/check-generated.sh`
keeps `channel-map.md` in sync.

The first engine start generates an ECDSA key and self-signed certificate and
writes the public certificate and its fingerprint to
`~/Library/Application Support/Fanous/tls/`. Signed builds keep the key in
the data-protection keychain; builds without a team identifier (ad-hoc
development builds) keep it in `tls/private-key.der` (mode 0600) and never
touch the login keychain, so there are no keychain prompts. `fanousd
reset-tls` discards the identity. Logs: `~/Library/Logs/Fanous/fanousd.log`,
and the same lines in the unified log: `/usr/bin/log stream --predicate 'subsystem == "org.fanous"'`
(the full path: zsh has a `log` builtin).

`fanousd --scene scene.json` (development and the bench) renders a scene
driven by the standard DMX patch; for that run its canvas, layer count, source
policy and library root win over the project's:

```json
{"canvasWidth": 1920, "canvasHeight": 1080, "fps": 60, "display": 0, "layerCount": 4,
 "media": [{"folder": 1, "file": 1, "path": "/path/loop.mov"},
           {"folder": 1, "file": 2, "path": "/path/still.png"}]}
```

Other apps' Syphon servers are folder 0 files 150–169 (live inputs), not
scene entries; an entry without `path`, `capture` or `screen` (an old
`syphon` one) is skipped with a warning.

Layers pick media with their Folder/File channels. The engine indexes the
library root (`~/Movies/Fanous Library` by default, `"library"` in the
scene to override): folders `NNN_name/` and files `NNN_name.ext`, numbered
1–255, ProRes/HAP `.mov` and stills playable, everything else marked "needs
transcode"; FSEvents keep the index current, metadata and thumbnails are
cached under `~/Library/Application Support/Fanous/cache/`. Explicit scene
`media` entries (test files) take precedence over the library.
The canvas is published as the Syphon server "Fanous – Canvas" (announced in
the Syphon directory only with the network on; under `--no-network` other apps
cannot list it, B340). No test announces a Syphon server: `SyphonOutput` and
`RenderService` announce only when asked, and every engine on the Mac would give
an announced test server a number for good. A Syphon test never asks: it hands a
client the server's `serverDescription` (`SyphonInput.connect(description:)`,
`SyphonInput.ServerInfo(description:)`).

Ingest: `fanousd ingest DIR out.mov` converts an image sequence from the
command line; the engine's ingest queue (`/api/ingest`) transcodes uploads and
"needs transcode" items to ProRes or HAP one job at a time at utility
priority, yielding when the compositor is busy, and moves originals to
`_originals/`. Remote clients upload with `PUT /api/upload/<folder>/<name>`
(a body over 1 MiB is streamed to `_incoming/`, a smaller one buffered, then
queued). Every route with its role is in `user/reference/api.md`.

State and roles (Phase 5, DESIGN.md §11): the UI talks WebSocket on
`wss://<host>:8443/ws` (hello → welcome with the `project` and `live`
documents, commands with acks, RFC 6902 patches per revision, `snapshot` for
a lagging client, `sub` for the `dmx`, `preview` and `thumbs` streams,
`unsub`, `stream` and `error`; every command is in `user/reference/api.md`).
Roles are monitor,
operator and programmer with optional passwords (`roles.setPassword`,
PBKDF2-HMAC-SHA256 in `~/Library/Application Support/Fanous/settings.json`);
`POST /api/login` returns the session cookie, `GET /api/session` shows the
cookie's role (null with the shell's Bearer token) and which roles are open. The local shell authenticates with the
token in `shell-token` (mode 0600). The project is autosaved to `project.json`
and loaded at start; `fanousd protocol-dts` prints `web/src/lib/protocol.d.ts`
(checked by `scripts/check-generated.sh`).

Web UI (`web/`, Svelte 5 + Vite, served by the engine from `web/dist`):
status bar and seven screens: Layers (rows with the resolved media, position,
intensity and the DMX inspector of the selected layer), Media (library browser,
upload, transcode, ingest queue), Inputs (cameras and capture cards, displays,
Syphon servers, audio and LTC inputs), Outputs (outputs and mapping), Patch
(fixture groups and blocks with collisions, `patch.set` and `patch.setMany`, a
512-cell monitor fed by the `dmx` stream), Show (cues, timecode, OSC, MIDI)
and System (readiness, machine, network, sync, roles, metrics, logs). The canvas preview
on the Layers screen uses WebCodecs (H.264 from VideoToolbox, `sub` stream
`preview`) and falls back to JPEG at 5 fps. Keys 1–7 switch screens.
`cd web && npm run dev` proxies `/api`, `/ws` and `/healthz` to a running
engine; `npm run build` writes `web/dist`. The web checks, in the order of
CI's `web` job: `npm test && npm run check && npm run build`; `check` is
`svelte-check` (types in the `.ts` files and the `.svelte` script blocks of
`tsconfig.json`'s `include`, Svelte's a11y rules, warnings fail). `typescript`
is 6: svelte-check's TypeScript 7 support is experimental (B247).

Outputs and mapping (Phase 6, DESIGN.md §9): the project holds `outputs[]`
(display identity, region, mode, intensity, blend edges with power and gamma,
black lift, corner pin and mesh warp, slices with source rectangle,
destination quad, masks (paths or library images) with feather, test pattern)
and `canvases[]`.
Commands `output.add`, `output.remove`, `output.set` (a JSON pointer inside the
output, validated as a whole) and `canvas.set`; `live.displays` lists the
connected displays by UUID and `live.outputs` whether each output is bound,
lost or unassigned. The engine opens one window per bound display, drives the
compositor from the clock-master display and presents the others from the
latest completed canvas; blend maps, warp fields and masks are compiled on
Control and swapped into the render thread. The Outputs & Mapping screen edits
all of it with handles over the output preview (`sub` stream `preview` with
`target: "output:<id>"`).

Show control (Phase 7, DESIGN.md §14–16): `project.timecode` selects LTC (any
CoreAudio input) or MTC (any CoreMIDI source) with project and per-layer
offsets; layers in the `timecode` play mode chase it. `project.cues[]` holds
cues with fades, timecode triggers and follows (`cue.add/set/remove`,
`cue.go/back/goto`, Space on the Show screen); cue values enter the resolver
as the internal source. The complete OSC address map is live (UDP 8000,
bundles with timetags). Show mode (`show.mode`) takes power assertions and
pauses ingest after the readiness check (`readiness.run/acknowledge`,
`live.show`). CITP/MSEX advertises the engine (`PLoc` on both multicast
groups) and serves consoles layer status, libraries, elements, thumbnails and
streaming frames over TCP (`live.citp`). `/metrics` and `/api/logs` feed the
System screen.

Install and release (Phase 8, `RELEASE.md`): `scripts/bundle.sh` assembles
`dist/Fanous.app` (shell + `fanousd` LaunchAgent + web UI) with the
hardened runtime; `CODESIGN_IDENTITY` selects a Developer ID and
`scripts/notarize.sh` notarizes and staples a dmg. First launch asks once to
allow the engine under Login Items. `scripts/soak.sh HOURS` runs the soak test
(scripted Art-Net, 1 s metrics samples, `kill -9` restarts) and writes a
PASS/FAIL report to `benchmarks/`. User documentation: `user/`.

An ad-hoc signed `dist/Fanous.app` gets a new code identity with every
`scripts/bundle.sh`, and TCC keys its grants on that identity. TCC books the
engine's grants on the shell (the LaunchAgent is registered through
`SMAppService` with `org.fanous.app` as parent bundle), so System Settings
lists one entry, "Fanous", under Camera and under Screen & System Audio
Recording. After a rebuild that entry keeps its switch on but no longer
matches the binary: the engine reads `notDetermined` / `denied`, and macOS
does not ask again. Reset the stale entries, then authorize on the Inputs
screen and switch "Fanous" on:

```
tccutil reset Camera org.fanous.app
tccutil reset ScreenCapture org.fanous.app
```

In the "Fanous may not be able to record the contents of your screen until it
is quit" dialog choose Later: Quit & Reopen quits the shell and the engine and
does not reopen a dev build (`open dist/Fanous.app`). A Developer ID build
keeps its identity and its grants.

A network filter that keys its rules on code identity (Little Snitch) is the
likely reason sync output can stay dead after a rebuild: it would hold the
new binary's flows until its alert is answered, and the engine shows nothing
of it beyond `sync.packetsDropped` in the live document. No alert was
confirmed seen, so this rests on timing. Measured 2026-10-30: the engine
started at 19:01:50 and its sync keepalives (broadcast to port 8002, one a
second) were dropped from the 19th packet on, the socket's send buffer
holding 18. The system log shows the application firewall's first flow from
that pid at 23:22:26, 4 h 20 min later, while the user was answering system
prompts at the keyboard; from then on the firewall saw each new flow at
once, and its own verdict was the known-app allow, so the firewall was not
the blocker. When `packetsDropped` keeps rising after a rebuild, look for a
pending filter alert, and check whether the engine's flows have reached the
firewall at all:

```
log show --last 1h --predicate 'process == "socketfilterfw" AND eventMessage CONTAINS "org.fanous"'
```

A "Handle flow" line for the engine's pid means the flow reached the
application firewall; in the run above that happened only after the delay.

`/api/metrics` reports frame timing, the DMX-to-photon estimate and audio
drift; `fanous-bench run` ramps layers until a frame drops or a layer shows a stale
frame (with `--dmx` stale frames are reported, not judged: the generator
bounces and reverses, each a hold by design) (`--effects
blur,edge`, `--dissolve 2`, `--ingest FILE` for the Phase 3/4 variants) and
`scripts/bench.sh sweep|phase3|drift` runs the matrices.

For Instruments, start `fanousd` or `fanous-bench` with `FANOUS_SIGNPOSTS=1`:
the os_signpost instrument then shows the intervals `tick` (compositor),
`gpu wait` (a tick waiting for its oldest frame in flight), `decode` (per
decode thread) and `open` (a layer opening its media) under subsystem
`org.fanous`, next to the GPU tracks when added to a Metal System Trace:

```
xcrun xctrace record --instrument os_signpost --env FANOUS_SIGNPOSTS=1 --launch -- .build/release/fanous-bench run --media DIR --layers 4 --headless
```

Off by default: signposts of an ordinary category go to the persistent log
store whether anything records or not (about 600 a second), and the
dynamicTracing category was not switched on by any `xctrace` template on
macOS 27.2. Measured 2026-11-03 (release bench, 4 × ProRes 1080p60 headless):
3.99 compositor mallocs per tick off, on and while recording, as before.

`xctrace show` reads the intervals back on the command line, without opening
Instruments (Xcode 27.3's release notes list this output as new; `xctrace toc
run.trace` prints the tracks and details a trace holds). Record as above with
`--output run.trace` before `--launch`, then:

```
xcrun xctrace show run.trace --track os_signpost --summary "Summary: Intervals" --function "string-matching:Subsystem=org.fanous"
xcrun xctrace show run.trace --track os_signpost --list "List: Intervals" --function "string-matching:Name=decode" --function "minimum-value:Duration=12ms" --sort Duration
```

The first prints the count and the shortest, average and longest duration per
interval name. The second prints every decode of 12 ms or more with its start
time and its decode thread, longest first, or `No Data` when none took that
long. `--time-start 94s --duration 2s` restricts either to a window of the
run, and `--format json` gives the same output with its times in nanoseconds.
An interval says when a decode was slow and on which thread, not where inside
it the time went (B391).
Checked 2026-12-16 with Xcode 27.3 (release bench, 4 × ProRes 1080p60
headless, a 5 s window): 430 `tick`, 1732 `decode` and 8 `open` intervals, and
a 2 s window of that run held 120 ticks and 480 decodes, 60 a second per layer.

To judge smoothness by eye, write seamless 10 s loops at 1920 × 1080 into the
library, which must exist (1.6 GB, about two minutes on an M1 Pro). It
refuses when a folder of yours already has number 254 or 255:

```
fanous-bench samples --dir "$HOME/Movies/Fanous Library"
```

Folder 254 holds three looks at 60p: warm glows, scrolling stained glass and a
starfield, whose sharp edges and points show judder plainly. Folder 255 holds
the built-in Motion test's layout (0/113) as files, at 24, 25, 30, 50 and 60p
in ProRes 422 HQ and at 60p in HAP Q. They move as fast as the generator does
on a 60 fps 1080p canvas (the bar 1920 px/s, the stripes 960 px/s), at every
rate. Held against the generator, which draws on every canvas tick, a file
shows what decoding adds. A layer shows the media frame of each tick without
blending, so a rate that does not divide the canvas rate (24, 25 or 50p on a
60 fps canvas) judders by its cadence, not by a fault. Every pattern moves a
whole number of periods per loop, so a hitch at the loop point is the
engine's.

## sACN manual test (sACNView)

The automated tests check multicast memberships in the kernel but cannot
receive real multicast (that needs the Local Network permission). Run this
with sACNView, or another sACN source, on a second machine, a console on a real
network, and the System screen's readiness list open. Patch Layer 1 on `S 1`.

- [ ] **Default route.** Mac and sACNView on the default-route network (Wi-Fi or
      Ethernet with gateway), Interface "All interfaces": S 1 multicast turns the
      status green and moves Layer 1.
- [ ] **Named NIC.** A second NIC (USB Ethernet) to the console network, Interface
      set to that NIC (`en7`): S 1 arrives; sACN sent on the other network is
      ignored.
- [ ] **All interfaces with a NIC without a gateway.** Same NIC, no gateway on it, Interface back to "All
      interfaces": S 1 still arrives (joined on every multicast interface).
- [ ] **Unplug and replug.** Unplug the USB NIC: readiness warns "Universe
      interfaces usable" for a named Interface; the status goes red once
      Signal lost after has passed. Replug: packets return within 5 s without touching anything.
- [ ] **Unicast.** sACNView unicast to the Mac's address on S 1: received, with
      the sender shown in the status.
- [ ] **sACNView receiving on the Mac.** Open a sACNView receive window for S 1 on
      the same Mac: both show multicast; note that unicast now goes to sACNView
      only.
- [ ] **Port held.** Quit Fanous, run `nc -u -l 5568`, start the engine: it runs,
      the log says "sACN port not bound: Address already in use; trying
      again", readiness warns "sACN port 5568 available"; Art-Net still works.
      Quit nc: within 5 s the log says "sACN listening" and sACN is back, no
      restart.
- [ ] **Load.** 32 universes at full rate for 10 minutes: no silent universe,
      the DMX to photon p99 under System › Live metrics stays where it is with Art-Net.
- [ ] **Priority takeover.** Two sources on S 1, priority 150 and 100, different
      levels: 150 wins; stop it: the 100 source takes over after 2.5 s, also
      with Signal lost after set to 10 s.
