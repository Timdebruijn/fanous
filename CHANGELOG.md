<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->

# Changelog

Dates are the day the phase was committed on `main`, for a release candidate the
day it was built. New entries go under Unreleased. The design each phase
implements is `docs/DESIGN.md`; known limitations are in `docs/BACKLOG.md`.

## Unreleased

- Release: 1.0.0-rc.24 is on GitHub as a pre-release with the signed, notarized dmg, built from main cbf3480 (PR #720)

## 1.0.0-rc.24 — 2026-12-23

- Web: svelte 5.61.1 → 5.63.0, runtime and compiler fixes (`$state` arrays after a checkbox group or multiple select changes, effect loops through unchanged deriveds, memory held after state writes in effect teardowns). 5.62 deprecates `{@const}` in runes mode and the `class:` directive; the UI now uses declaration tags with `$derived` and `class` objects, the built stylesheet is byte for byte the same (PR #712)
- Web: vite 8.4.4 → 8.4.5 (rolldown 1.5.0 → 1.5.1); build tool fixes, none in a path this build uses (PR #713)
- Web: vite-plugin-svelte 7.3.3 → 7.4.0 (a `compiler` option, not used here; prebundling again in every dev server environment when the Svelte options change) (PR #714)
- Dependencies: Playwright 1.66.0 → 1.66.1 for the e2e suite (Chromium 160 → 161) (PR #715)
- Web: svelte-check 4.8.1 → 4.8.2, a cache for incremental TypeScript 7 runs, not used here. TypeScript 7.1 is stable now and a trial of the type check on it passes; it waits for svelte-check to stop calling it experimental (B247) (PR #716)
- Web: the fields of the Timecode panel line up, Go to ends where Back ends, and Play on layer shows one arrow. On a phone the seven screens fit on one row of the rail and Back stays inside the column (PR #718)
- Docs: new row B566 for what a trace of B391's late frames showed. In the long compositor ticks that were looked at, the bench's threads ran on efficiency cores and none on a performance core, which stood unused. In all 11 late frames that were timed the command buffer reached the kernel 2.7 to 5.0 ms after `commit()` (ordinarily 0.02 ms); in the one that was traced, the thread handing it over waited 2.7 ms for a core and was preempted for 5.2 ms after running on an efficiency core. The long ticks do not need the file cache: at 4 layers they come with the media file out of the cache as well. A `.userInteractive` thread is also woken 2 to 3 ms late by `mach_wait_until` (a time-constraint thread 0.02 ms). Why the threads were on those cores, whether that causes the late hand-over, and whether the installed engine or a display run sees the same, are not measured. Row B391 points at it (PR #711)
- Docs: row B391 holds what a System Trace of the slow sample reads showed. The wait is in the `pread` that fetches a sample (69 ms of a 70 ms decode). CoreMedia opens the media file with data caching off, so a file that is not in the file cache is read from storage for every frame and stays out of the cache; with the file in the cache the same reads come from memory. With the bench's one file not in the cache 4 of 12 runs of 60 s had a spell of slow decodes, with it in the cache none of 6 did, but five of those drew 1 to 3 late frames; counts this small do not size the difference. Reads of one file by 16 layers wait for each other either way. What slows the disk in a spell, and why frames come late with the file in the cache, are not measured (PR #710)
- Docs: row B565: one failure of `WebSocketSessionTests.theReceiveBudgetRefusesTheSessionThatGoesPastIt` on a hosted CI run, where a TCP connection over 127.0.0.1 in the test's own setup was not ready within 10 s; green on the rerun, cause not shown (PR #709)
- Tests: the target socket of `ListenerRecoveryTests.aFixedTargetNamedLocalhostGetsFeedbackAfterARecreate` takes its port from an IPv4 socket. A dual-stack socket bound to port 0 can get a number that an IPv4 socket of another process holds, which then takes the replies from 127.0.0.1: reproduced in 4 of 77 100 looped runs, all on a port a system daemon held; with 3000 IPv4 sockets held by another process the test failed 7 of 40 runs before and 0 of 40 after. Whether the one failure of 2026-12-02 was this is not shown: it would be about 1 in 1600 full runs (B562, PR #708)
- Docs: the development guide shows how to read the engine's signpost intervals back on the command line with `xctrace show` (Xcode 27.3): a summary per interval name, and the list of decodes over a given duration with start time and thread, as text or JSON (PR #707)
- Docs: the benchmark page records the headless runs made after the update to macOS 27.3 and Xcode 27.3 (2026-12-16): three ramps and the 6-layer 4K60 step repeated. Below the edge the GPU p99 is where the November ramps had it; 6 layers at 4K60 passed five times out of five an hour after the first runs, and not every time in the first hour after the update, with the Mac still busy. Six pairs of report files are added (PR #706)
- Release: 1.0.0-rc.23 is on GitHub as a pre-release with the signed, notarized dmg, built from main 2cd97f1 (PR #705)

## 1.0.0-rc.23 — 2026-12-16

- Dependencies: swift-log 1.17.2 to 1.18.0 (`StreamLogHandler` writes control characters escaped, so the engine's stderr log is one line per entry; `localtime_r` for its timestamps; tools version 6.2.3, the compiler minimum already in force) (PR #703)
- Release: 1.0.0-rc.22 is on GitHub as a pre-release with the signed, notarized dmg, built from main 30285c7 (PR #698)
- Web: svelte 5.60.2 → 5.61.1, runtime and compiler fixes (awaited values in `{#each}` items and `style:` shorthand, derived teardown after an error boundary, `flushSync` inside `$effect` in async mode) (PR #699)
- Web: svelte-check 4.7.9 → 4.8.1, experimental TypeScript 7.1 support; its `typescript` peer range now includes `^7.1.0` (7.0.2 is still outside it and 7.1 is not stable, B247 updated) (PR #700)
- Web: vite 8.4.1 → 8.4.4 (rolldown 1.3.4 → 1.5.0); build tool fixes (sourcemap handling for CSS `?url` and glob imports, worker output per build environment, import-map chunk escaping) (PR #701)
- Dependencies: Playwright 1.65.2 → 1.66.0 for the e2e suite (Chromium 159 → 160; new retry rules and project web servers, none used here) (PR #702)

## 1.0.0-rc.22 — 2026-12-09

- Ingest: a source tagged with a rotation that is not a quarter turn or a flip is turned upright by a video composition built with `AVVideoComposition.Configuration` instead of the `AVMutableVideoComposition` deprecated in macOS 26; a 30° test clip comes out byte for byte the same (measured on macOS 27.2), and `Transcoder.swift` builds without warnings (B564) (PR #696)
- Platform: the minimum is macOS 26 (was 15; ADR-0023). macOS 15 was never built on or tested (CI runs macOS 26, development macOS 27), and ingest of a clip with audio already needed 26 and failed on 15 with an error the guide did not name. Every Mac that Fanous supports can run macOS 26. The guard on the audio track is gone (PR #695)
- CI: the four GitHub Actions the workflow uses are named by commit instead of by a major tag (the same code as the tags pointed to on 2026-12-08), and the dependency register lists them (PR #694)
- Backlog: row B74 (NDI, after 1.0) names Open Media Transport, an MIT-licensed network video protocol, as a candidate to look at when NDI is picked up (PR #693)
- Docs: the dependency register records what a review of every dependency found on 2026-12-08: swift-collections is not used, Syphon had one commit in a year, the two font repositories are archived, and why TypeScript stays on 6.0.3 (B247); ADR-0018 no longer says a CI job checks the lockfiles against the register, which was never built (PR #692)
- Docs: the three pictures that show the engine version (the System screen, System › Logs and the last frame of the README tour) read "engine 1.0.0"; they still read 1.0.0-rc.19. The System pictures are taken without an output on a display, so the status bar reads "0 outputs" and the GPU tile 0.0 (PR #691)
- Release: 1.0.0-rc.21 is on GitHub as a pre-release with the signed, notarized dmg, built from main f659dad (PR #690)

## 1.0.0-rc.21 — 2026-12-07

- Web: svelte 5.59.2 → 5.60.2, runtime and compiler fixes (deriveds read outside an effect while a batch is pending, state proxy checks in an active batch, FLIP sizes in flex flow) (PR #684)
- Web: vite 8.4.0 → 8.4.1, build tool fixes (merged environment configs, rolldown updates) (PR #685)
- Web: @sveltejs/vite-plugin-svelte 7.3.2 → 7.3.3 (path normalising for style preprocessors, one dependency fewer) (PR #686)
- Dependencies: Playwright 1.65.1 → 1.65.2 for the e2e suite (its own dependencies with advisories updated; the same Chromium) (PR #687)
- A hand-edited `settings.json` nested deeper than 64 levels no longer kills the engine when a machine setting is saved (it overflowed the stack writing the file back): it is refused as an unreadable file is, the command fails and the file is left as it is (PR #682)
- Engine: the preview encoder's "preview encoder lost; making a new one" and its end "preview encoder delivering again" are logged at most once a minute (`FlapLines`, as the sync path and the CITP beacon); a session that keeps failing and recovering logged a pair per cycle; the remake itself does not change (PR #675)
- Engine: sACN source names, the "sync sending" target and System › Sync's same-id sender build their IPv4 address text with one helper (`UDPSend.text`, on a stack buffer, one allocation fewer on each path); the texts are byte-for-byte the same. (PR #676)
- Cue timecode: the LTC park rule (B290) and the rate-change rule (PR #662) are one expression: a step back of at most two frames of the slower rate keeps the last time when the clock is not running or the rate just changed; the same result in every case. (PR #678)
- Web: System › Watchdog turns the menu's choice into `watchdog.set`'s argument in place; the one-caller helper `watchdogArg` and its test are gone and `WATCHDOG_CHOICES` is no longer exported; the command sent is the same. (PR #679)
- Release: 1.0.0-rc.20 is on GitHub as a pre-release with the signed, notarized dmg, built from main 4685ab3 (PR #673)
- The vendored Snappy and HAP sources build without warnings: the 40 implicit 64-to-32-bit narrowings the Swift 6.4 toolchain's build system reports are explicit casts to the same types now; the compiled code does not change (`Sources/CSnappy/VENDORED.md`, `Sources/CHap/VENDORED.md`, B563). (PR #667)
- A `FANOUS_HOME` that is set but empty or relative is refused where every path is built (`AppPaths`), so the shell app, `protocol-dts` and a test process started without `scripts/test.sh` stop on it too (exit status 64) instead of running on the real home; the checks in `reset-tls`, `fanous-bench` and `scripts/test.sh` are gone, and the engine keeps only its line in the unified log. (PR #674)

## 1.0.0-rc.20 — 2026-12-02

- Docs: B332, the stability review's leftover suspicions, measured: five fixed in their own PRs (one of them found in review), nine done by earlier ones, eight cleared (three with a new test), sixteen left with what each measurement needs (PR #664)
- Docs: row B562: one failure of `aFixedTargetNamedLocalhostGetsFeedbackAfterARecreate` in a full run, where the values sent once more to a fixed OSC target after its first datagram did not arrive; not explained yet (PR #671)
- A `FANOUS_HOME` that is set but empty or not an absolute path stops `fanousd` and `fanousd reset-tls` (exit status 64, the reason on stderr, the engine's also in the unified log) before they open anything under a home folder, instead of running on the user's real home; `fanous-bench` does the same, and `scripts/test.sh` refuses a relative one before any test runs (PR #656)
- Docs: row B13 moved to After 1.0 by the owner's decision of 2026-12-02: the CA profile for iPads comes after the release, with what was established about the present certificate (valid 3650 days, a self-signed leaf, not offered as a file), for which a step-by-step for trusting it on an iPad was not written: by Apple's documented requirements it would probably not work, and nothing was tried on a device (PR #661)
- Engine: a timecode cue fires once when the source changes its frame rate (25 to 30 fps, keeping its time); it fired again when the new rate's frames, which read a little earlier, passed its trigger (B332) (PR #662)
- Engine: a preview encoder session the system invalidates, or whose encode call refuses a frame as invalid, is made again (at once, then at most once a second while new ones keep failing, the loss logged once); before, the H.264 preview stayed frozen while any H.264 viewer was left (B332) (PR #660)
- Engine: the generators' clock wraps at 60 s instead of a day, so the test card's motion bar and the colour sweep keep even 60 fps steps after 9 hours (they moved in 3.9 ms grains, 7.8 ms after 18 hours) (B332) (PR #657)
- Engine and web UI: in show mode the watchdog can be turned off (`watchdog.set` with null; System › Machine › Watchdog greys every other choice there), so an engine it keeps ending can be stopped from doing so without leaving show mode; a bound is still refused in show mode, and the show lock refuses both; Off holds for the run even when `settings.json` cannot be written (PR #649)
- Docs: more of the owner's decisions of 2026-12-02 are recorded: row B38 closed (the probe pinning is the recurring checkbox in RELEASE §6), B74 and B407 moved to After 1.0, and B10, B30, B196, B252, B298, B392 and B518 moved to the Watch table, which now also holds rows that wait for a defect or a need to show itself in use, or for the next work in their area (PR #651)
- Docs: retake the System › Network picture with the same placeholder host, address and TLS fingerprint as the System screen pictures (PR #652)
- CI: the `tsan` job also runs `MetricsRingTests` (B331's reader beside the render thread's writer) under the thread sanitizer (PR #653)
- A MIDI or MTC input whose CoreMIDI client is refused after the input was stopped (a device change or the engine's stop while the client was being made) no longer writes that error on the stopped input or logs it afterwards (PR #654)
- Tests and docs: B440 struck as not reproduced. In 3600 ProRes and HAP files with a damaged later frame (its bytes, its sample-table entry), and with a volume ejected during playback, no stop was seen: a damaged frame either still decoded or came back as a decode error that the layer skips. The guide no longer lists such a file as one that stops the engine at every selection; it now names the cases where a file that is fine can be listed as unreadable, and the unmarked sound read (PR #659)
- Engine: a command whose JSON Pointer path and value would nest the project deeper than 64 levels (`project.set` under `/ui`, `output.set`, `timecode.set`) fails with `invalidArgs`; a path of about 170 tokens, sent by anyone with the programmer role (anyone on an install without a programmer password), overflowed a thread's stack and crashed the engine; a `project.json` nested deeper than 64, which crashed the engine at every start from about 180 levels, is kept aside at start as an unreadable one is (B332) (PR #665)
- Engine: JSON nested more than 64 deep is refused before it is decoded on `/api/login`, `/api/library/folder` and the WebSocket: about 450 levels sent before authentication overflowed the connection queue's stack and crashed the engine (B332) (PR #655)
- Tests: the UDP flow tests count only the UDP sockets on the receiver's port: the old count could include a TCP socket of another test with the same number, which fits the one failure of `silentOSCFlowsAreReleased` in a full run ("-1 flow sockets left"; the TCP socket itself was not seen in that run); the two OSC tests of row B560 lost no datagram in the logs or in 400 runs of their suites (PR #669)
- Docs: retake the Outputs screen pictures for the fourth tab (Audio): getting-started output, canvases, outputs, wall wizard, wall panel, corner pin, masks, screens-warp, README outputs-warp and the tour.gif warp frame; also the readiness list (30 items), the System screen and Machine panel pictures (with the Watchdog row) and the tour.gif System frame, and the Universes settings picture (Two Art-Net senders) (PR #640)
- Docs: DESIGN §12 says the Outputs screen has four tabs and that the audio device sits on its Audio tab, not on System: the tab (output device and offset) is built, the output pair per layer is not (B76) (PR #648)
- Numbering a Syphon server on the Inputs screen (`syphon.number`) works in show mode, so a server that first appears during the show is usable without leaving it; the show lock still refuses it (PR #643)
- Web: a GO at the last cue, a Back at the first and a Go to of a missing number show the yellow banner with what to do next; a repeated refusal keeps one row in Recent messages (PR #641)
- Readiness: item 30 "Sync machine id not shared" (`syncid`) warns, never blocks, while sync packets with this Mac's id came from another sender in the last minute (a copied `install-uuid`) and names its address; System › Sync shows its red "with this machine id" by the same rule, with the address (`live.sync.sameIdFrom`) (PR #642)
- Web UI: System › Machine › Watchdog sets the watchdog's exit bound (Off, the default, 30 s, 1 min, 2 min, 5 min) through the new command `watchdog.set`; it applies at once, `live.watchdog` shows it, and settings.json values outside 5–3600 s are now ignored at start (B283) (PR #644)
- Docs: ADR-0022 accepted: Art-Net on one BSD socket read on the DMX queue, as sACN and sync already are, so that the DMX-to-photon time of Art-Net starts at the kernel's receive time (B311); by the owner's decision of 2026-12-02 it is built after 1.0 (PR #599)
- Docs: the owner's decisions of 2026-12-02 are recorded: rows B56, B541, B546, B552 and B561 closed, B557 moved to the Watch table, B275 and B311 to After 1.0; DESIGN §14 no longer lists manual library rescans for show mode (PR #645)
- Docs: row B148 struck: counted again on a quiet Mac, a dissolve on layers with blur and edge allocates nothing beyond its draws (headless, quiet Mac) (PR #639)
- Docs: row B252 notes that no test checks order across two new OSC flows since PR #635, and what the held-bundle test showed while it did (PR #637)
- Tests: `scripts/test.sh` caps the parallel run at the core count (the `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH` environment variable; `FANOUS_TEST_WIDTH` overrides): the 90 to 180 late `waitUntil` waits of a full local run are gone in seven capped runs, and the run was no slower (51 to 54 s at width 10 in five of six runs, 66 s in the sampled one; 45 to 135 s uncapped) (B556, PR #633)
- Tests: the held-bundle limit test sends its probes and its burst of five bundles from one socket, so the burst keeps its order (two flows starting together reorder a burst, B252) (PR #635)
- Engine: OSC feedback lost on a released or replaced path is sent again (B555): after a network change that made the OSC listener fail, a change that went into the target's dead flow just before its release, a value still queued on the engine's own connection when the target's flow replaced it, and every value after a bundle held for its timetag ran late from the released flow no longer leave a stale value at the console until it changes again; the fixed target (or a subscriber answered on its own flow) gets its values once more when its first datagram makes its flow the reply path; the guide says how a console started after the engine gets the current values (a `/get` at start) (PR #632)
- Tests: the "waitUntil margin" line of a late wait also gives the wall time it ended at and how often it polled, to measure row B556 from the logs of the next full runs (PR #629)
- Engine: with one client connected and 16 layers the engine uses about 1 % CPU instead of 14 to 22 % (release build): the DMX part of the 10 Hz live document is built directly instead of through JSONEncoder and back, 0.25 ms instead of 39 ms per tick at 16 layers console only and 0.75 ms instead of 111 ms at 32 layers with a UI value on every parameter (optimised build); the document is unchanged (B24) (PR #626)
- Engine: a second engine that refuses to start because one already runs writes "fanousd is already running (pid n): one engine per user" to the unified log (subsystem `org.fanous`) as well as stderr, so a refused start under launchd, whose stderr goes nowhere, leaves a line in Console (B183) (PR #621)
- System › Network: a Listeners line per listener the engine started (HTTPS, Art-Net, sACN, OSC, CITP), "listening" or in yellow "not listening: …" while one is down, from the new live key `system.listeners`; CITP reads "not listening" instead of "not running" while its listener is down (B183) (PR #622)
- Tests: the device-switch, capture-renumber and timecode-swap tests wait for their whole outcome instead of reading it at the first sign: the mixer's error after `isRunning` is false, no "no signal" from a 2 s real clock, and an open MTC input judged by an error or a device (PR #627)
- An external disk, a share or a cloud folder that does not answer holds at most 4 of the 8 threads that open files, so files elsewhere, the Mac's own disk included, go on opening while an operator steps through clips on it (B365); a layer that took back a stuck open of its file because no fresh open could start opens the file afresh once one can (PR #624)
- Docs: backlog row B556: in the four full local suite runs read, many waits end after 5 to 9 s of their 10 s, which makes that default deadline marginal on the development Mac (PR #617)
- Docs: review points of the last merge rounds: the guide says an AcCancelMerge lapses after 3 s without the console's own packet, that the live document is only rebuilt while a client is connected and that "audio output opened" names the device; the decision notes in the backlog start a sentence; one line of AGENTS.md is wrapped (PR #618)
- Docs: row B391 records the bench PR #537 still owed, against the commit before it: no difference seen in three runs of each build; one run of each drew stale frames at one step (PR #619)
- Engine: a sync path or CITP beacon that keeps failing and recovering logs its failure line at most once a minute, each
  with its end line (B42 follow-up) (PR #620)
- Selecting the clip a layer plays while a newer selection is not answering keeps it playing instead of opening it again from its start (or "is waiting" over it); an open the layer left while it was still running is taken back when its file is selected again, so rolling between that file and what the layer plays keeps one thread on it (a given-up one only while no fresh open can start); and "media open answered after a newer selection, dropped" is a warning only after that file's "not answering" (B514) (PR #623)
- Readiness: a library volume that answers later than 3 seconds (a slow network mount) fails the free disk and library checks once instead of at every check: a later check shows the last answer, under a minute old, with ", answered N s ago in M s"; turning show mode on still needs an answer within 3 seconds, and a volume whose reads take more than about half a minute can still fail some checks (B231) (PR #595)
- Readiness: a new item, Project folder writable (`home`; the live `show.readiness` list gains it), fails while the last project save or show-mode state write failed, when `~/Library/Application Support/Fanous` cannot be written, or when the volume of `~/Library/Application Support/Fanous` has less than 1 GB free (B188) (PR #600)
- After a crash or Engine › Restart Engine in show mode the values the UI, OSC and MIDI set come back, and each layer plays its clip on from where it was, up to a second back (B334) (PR #608)
- Tests: the stop test waits up to 60 s for the MIDI map id correction, which runs on a background queue, instead of 10 s; it failed at that wait in two full suite runs (PR #614)
- Docs: backlog row B555 for the OSC feedback datagram that sometimes never arrives in full local suite runs; the mechanism is not measured yet (PR #615)
- Docs: the owner's decisions of 2026-12-01 on the backlog's decision rows are recorded; rows that only wait for an outside trigger moved to a Watch table and four features to an After 1.0 table (PR #596)
- Engine: a long drag is one undo step of one op per edited value instead of one op per step, copied whole at each: 10 000 steps take 0.14 s on the control queue instead of about 4 s, and their undo 19 µs instead of 12 ms (B323) (PR #590)
- Tests: the listener recovery tests wait up to 60 s for the first OSC feedback datagram of a step instead of 5 or 10 s, and check that nothing else comes in a 0.3 s window that starts after it; the timecode swap test waits for the feed thread's second read (PR #609)
- Engine: a cue GO while the last cue is current, a BACK at the first and a GOTO to a number no cue has are refused with `notFound` ("no next cue", "no previous cue", "no cue 7") instead of answering ok and doing nothing; a refused OSC project load is throttled and shown on the OSC panel like any other refusal (B324) (PR #584)
- Engine: a WebSocket client that connects while no other is gets the current live document in its `welcome`, not the one of the last client's time (or an empty one after the start) (B377) (PR #594)
- Engine: the frame-metrics ring is stored as atomic words, so the live document, `/metrics` and the ingest queue no longer race the render thread when they read it (ThreadSanitizer measured the race; no copy of the ring was ever made), and a reader no longer gets the record being written or one overwritten during its copy (B331) (PR #598)
- The project is saved at least every 10 seconds while changes keep coming (a held fader, a mapping drag), and a save that fails (a full disk, an unwritable folder) is kept and tried again every 10 seconds, so the newest change is written once there is room; the log reads "autosave failed" once a minute while it lasts and "autosave works again" after (B322) (PR #588)
- Rescan on the Media screen (`POST /api/library/rescan`) reads the files listed as unreadable again, so a file whose read failed once (a permission fixed since, a slow network volume) can become playable without changing it (B216) (PR #591)
- Engine: the ArtPollReply names the address and MAC of the interface on the poller's subnet instead of the first address and a zero MAC (B166) (PR #592)
- Web: a browser asks for the role it last logged in as and says "Logged out" when an engine restart or an expired session left it a lower one; a login as operator stays operator while programmer is open (B184) (PR #601)
- Web: two Art-Net senders on a universe keep its pill green with "2 senders"; only a refused or replaced sACN source or a third Art-Net sender turns it yellow (owner decision 2026-12-01 on PR #538) (PR #603)
- The show lock covers the library: New folder, Import, upload and Transcode are refused while the show is locked (REST 409 with the WebSocket's text); jobs already queued or running go on, and cancel and remove of an ingest job are not refused (B171) (PR #602)
- Engine: a watchdog logs a frame loop or control queue that has not moved for 2 s, every 10 s while it lasts and once when it moves again; ending the engine after a stall, so launchd restarts it, is off unless settings.json sets `watchdog.exitAfterSeconds` (B283) (PR #605)
- App: opening Fanous.app or Start Engine no longer restarts an engine whose process lives when `/healthz` does not answer (port 8443 held by another program, a slow start, a hang); only an engine launchd shows not running (exit 78 included) is registered afresh, and on Start Engine also one whose state it cannot read, never while the engine holds its lock, and the Engine menu and a dialog say "Engine running (pid n) but not answering on port 8443" instead of "Engine not running" (B282, B183) (PR #604)
- Engine: sync packets with this machine's id from another sender (a copied `install-uuid`) are counted (`sync.sameIdPackets`), logged and shown in red in System › Sync instead of vanishing silently (B179) (PR #586)
- Engine: a released preview encoder goes to the oldest waiting viewer, also when room appears in the middle of a rebalance (B253) (PR #597)
- A Syphon server gets a number (folder 0, 150–169) only when it is picked: Number on the Inputs screen (`syphon.number`); numbers a project has are kept (B343) (PR #606)
- Tests: the OSC feedback server tests wait up to 60 s for a datagram, the mixer sum test sets the host clock it renders on, and the CITP stall tests run on a virtual server clock (`CITPServer.uptime`, default unchanged) instead of a 0.3 s or 2 s real one (PR #611)
- Art-Net: a universe can merge two consoles, highest value (HTP) or latest change (LTP), in its Two Art-Net senders setting; standby stays the default (B502) (PR #564)
- Engine: show mode logs warnings and errors only, draws live layer thumbnails once a second, keeps one H.264 preview
  encoder per canvas, and readiness warns about an output display in a mirror set (B42) (PR #607)
- Docs: backlog rows B231, B247, B89 and B108 keep the five-cell table layout (a sixth cell, bare or escaped pipes in cells), and the finished rows B19 and B62 are struck (PR #570)
- Docs: backlog rows B274 and B359 struck as done by PR #560 and PR #532, B276 narrowed to what is still open (PR #571)
- Docs: DESIGN §4.2 describes the decoder request, the frame selection and the ring depth as the code has them (B374) (PR #572)
- Docs: the release checklist pins the readiness probes to the macOS release the notes name (B38) (PR #573)
- Engine: no project change commits after the stop's last flush; a command arriving then (on an open WebSocket or REST connection, a running OSC or MIDI command, an OSC project load) is refused with `stopping`, and an engine correction (the MIDI map ids) is dropped and logged, instead of being lost at the exit (B244) (PR #589)
- Engine: an upload the engine stopped or crashed during no longer stays in `_incoming` for ever; the next start moves every file there that no ingest job holds to the Trash, unless the ingest queue did not load cleanly (B158) (PR #587)
- Engine: **Remove** on a failed upload job moves its copy in `_incoming` to the Trash instead of leaving it there, unlisted (B215) (PR #593)
- Tests: the AVAssetReader frame reads of the ingest tests run off the cooperative pool (B157) (PR #583)
- Engine: a timecode settings change applied during or after the engine stop no longer starts an LTC or MTC input that
  nothing stops (B360) (PR #577)
- Engine: a HAP frame encoded larger than its track (HAP, HAP Alpha-only) is refused with the decoder error instead of
  drawn sheared or cropped (B362) (PR #576)
- Engine: a timecode clock held by an MTC locate goes Freewheel and then Lost, counted from the unplug, when its MIDI
  source is unplugged, and keeps its position until the sender sends again, instead of reading Locked with no source
  (B409) (PR #579)
- Engine: an output window stays open through a display change that leaves its display's size, scale and refresh rate as
  they were, such as the main display moving, so the projector no longer blinks (B313) (PR #580)
- Engine: a HAP R file with the registered codec type `Hap7` (as Vidvox's tools write it) plays and gets a thumbnail;
  before, the library listed it as needing a transcode ("Hap7 is not ProRes or HAP"); `HapR` still plays; after the
  update every library probes its entries that carry a reason (needs transcode, unreadable) once again (B341) (PR #578)
- Engine: the thumbnail of a ProRes file decoded to packed 4:2:2 (the software decoder's v216, at the few frame sizes
  the hardware decoder refuses) fills its frame instead of drawing at half width between black bars (B149) (PR #581)
- Engine: the texture cache for packed ProRes decoder output (4444, XQ, and the software decoder's v216) is bounded at
  twice the frames a layer holds; the growth the row named was not reproduced (B297) (PR #585)
- Engine: a render thread that did not stop within 1 s and the driver started after it no longer run the compositor tick at the same time: the new driver's ticks are skipped while the old thread is inside one, a late tick of a stopped display driver no longer steps every clock back about 1 s, and `/metrics` counts both as `overlappingTicks` and `staleTargets` (B276) (PR #582)
- Engine: each command buffer in flight has its own uniform set, so a headless or offscreen tick under GPU load no longer draws with a later tick's uniforms (B314) (PR #537)
- Tests: the B405 test in `StaleFrameTests` marks the closures its tick thread calls `@Sendable`, which removes three compiler warnings on Swift 6.4 (PR #569)
- Tests: the slow-reader and quiet-client checks of `ConnectionLimitTests` drive the HTTPS server's deadlines with a virtual clock (`HTTPSServer.uptime`, test-only) instead of real sleeps, so a starved runner can no longer make them fail (PR #565)
- Tests: an empty password or an empty salt reaches PBKDF2 without a trap and is refused at login; the B330 suspicion is cleared (PR #566)
- Engine: a thumbnail is written to a temporary file and renamed into place, so a crash or a full disk part way leaves
  no truncated JPEG that the Media and Layers screens and CITP would serve (PR #568)
- Engine: a display driver whose `nextDrawable()` times out now ticks the compositor without a drawable instead of skipping the tick, counts it
  in `/metrics` `drawablesMissed` and logs the first miss of each run, every 60th miss in it and the drawables' return, so the other outputs,
  previews and sync get a tick about once a second instead of none; the 1 s wait stays (own clock: ADR-0006) (B275) (PR #567)
- Engine: the show-mode readiness timer is swapped under a lock, so a show-mode change on the control queue and the
  engine stop no longer race on it (B357) (PR #574)
- Engine: a hand-edited project that spells one layer or live-input number twice (`"1"` and `"01"`) reads the canonical key every time instead of by hash order, and logs the other at start (B335) (PR #575)
- Engine: two closures in the audio mixer no longer use `$0` inside a `defer`, which Swift 6.3 on the CI runner does not
  compile (main's CI could not build since PR #528; Swift 6.4 accepts it) (PR #561)
- Engine: a library file being written settles only 2 s after the listing it is compared with, not at a second scan right after the first; a test baseline race on the hosted VM fixed with it (B430 follow-up) (PR #562)
- Engine: an output on a display that has no screen yet (a hot-plug window) no longer stops the compositor: the headless driver ticks until the display's window and driver exist (PR #560)
- Art-Net: the first console on a universe is in control and a second is its standby, with a warning, taking over after the first's silence or at once on ArtAddress AcCancelMerge, instead of the two flickering between their looks; a third sender is ignored (B306) (PR #552)
- CI: a draft pull request runs no jobs; marking it ready starts its run. The one macOS runner stood queued behind
  drafts while main's run waited (PR #559)
- Engine: a layer whose file selection has not come keeps saying so through the shown clip's own errors, says when a selection waits for a free open, and reopens a live input it still shows when that comes back (B380, B366) (PR #531)
- Web: a test pins that the client reconnects when the engine drops it instead of sending a snapshot; B304 struck as done by #480 (PR #534)
- Docs: show-day checklist items that keep the output displays black while the engine restarts or after a crash, a troubleshooting section "An output shows the desktop" and a known limitation; B327 keeps the engine part (PR #544)
- Tests (B403): the CITP cap test prints the server's log when a console within the cap gets nothing; 630 loaded runs did not fail (PR #529)
- Tests (B376): the Syphon publish malloc test wants at least 18 of 20 publishes at 4 allocations, so a rare publish that allocates more inside Metal no longer turns `check-mallocs.sh` red (PR #535)
- Tests (B398): the library root switch flake did not come back in 220 loaded runs (PR #469 closed its likeliest cause, the cache-write race) (PR #536)
- Tests (B378): `UDPFlowTests` drives the flow idle time and the OSC rate limit without real waits, about 30 s to 4 s (PR #541)
- Tests (B379): `AudioTests` and `MovieWriterTests` run on the hosted CI runner (PR #542)
- Engine: `HTTPSServer.boundPort` is an atomic and `AudioMixer.keepRunning` is guarded, two data races the thread sanitizer reported (PR #548)
- Engine: a movie picture goes back to its decoder only once the GPU has read it, also when the GPU runs several ticks behind (B405) (PR #539)
- Docs: B385 measured, the pop loop keeps last tick's shown frame and the one before (PR #547)
- Tests: the clock's cadence under ±0.5 ms of target jitter, measured and pinned (B381, B382) (PR #551)
- Engine: a cue fade starts from what the parameter shows when the cue fires (a console, UI or MIDI value that took it since included), not from the last cue value, so it no longer jumps back before fading (B446) (PR #549)
- Engine: a file still being copied into a numbered folder is read once, after it stops changing for 2 s, not at every rescan while it grows (where it showed as unreadable), and its growth no longer makes every client fetch the library again; clients refetch once after a probe batch, so a newly read file reaches the Layers picker (B430) (PR #543)
- Engine: a layer whose library file failed to open opens it again once the library reads it changed (replaced, re-saved, copy done), not in a loop on an unchanged file; a missing number is no longer opened twice when the library changes during its open (B299) (PR #530)
- Engine: a sync slave held at its last frame under a longer master reads held (offset 0) and is silent instead of
  repeating 100 ms of its audio (B400) (PR #533)
- Engine: a sync master's packet carries its positions for the time it leaves, not the tick's, so a remote slave no
  longer lags by the tick's CPU work and the sender's wake (B425) (PR #555)
- Engine: the sync packet carries each master layer's in and out frame and play mode after its layer records (older
  receivers ignore them), so a slave no longer shows the frame past a loop's wrap, a once end or a bounce turn (B426) (PR #554)
- Engine: decoding a frame makes no sample request or output box of its own: 4 fewer allocations per ProRes frame, 2 per HAP frame (B310) (PR #540)
- Engine: sACN's DMX to photon starts at the kernel's receive time, so a wait for the DMX queue shows in the metric; Art-Net unchanged (B311) (PR #526)
- Engine: a dissolve under the Normal blend fades the outgoing file's sound out instead of holding it at full volume
  and cutting it at the end (PR #553)
- Engine: Scrub shows the frame at the In point, also when In moves down with Out above it; switching into Scrub now cuts to the In point instead of holding the running frame (PR #556)
- Engine: a scrub or timecode chase going back shows its frames instead of holding one picture (B373) (PR #545)
- Engine: a DMX packet and the DMX tick allocate nothing on the DMX queue once the universe and its sources are known, HTP merges included (43–45 per packet and 385 per tick before) (B307) (PR #557)
- Engine: a tick no longer waits on the preview locks a subscribe or unsubscribe holds; it reads subscriber counts and the streamer list it took last (B309 follow-up) (PR #550)
- Engine: Freeze takes its canvas copy from a spare made ahead instead of making one on the render thread, and a frozen output with nothing to hold draws black, never live (B315) (PR #558)
- OSC: a cue, show or timecode command that arrives in the second the engine is still starting runs once the engine has wired its handler instead of being dropped; GO and BACK as their net count, MIDI cue actions too (B326) (PR #525)
- OSC feedback: a subscriber or the fixed target that sent to Fanous before gets its confirm and its values again, also after the OSC listener was made again (B352) (PR #546)
- Engine, web: a universe whose sACN source the 16-source limit refused or replaced, where a third Art-Net sender is ignored or two Art-Net senders share it, show it in the status bar and the Universes panel, and universes refused past the 256 held show in the Universes panel; new live keys `dmx.universes[].limits` and `dmx.universesRefused` (B347) (PR #538)
- Web: vite 8.3.8 → 8.4.0 (rolldown 1.3.4); same bundle size, smaller source map (PR #505)
- Engine: a layer's file stays marked until its first frames decode, and while one decode call runs past a second, so a file that stops the engine there twice is listed as unreadable (B440) (PR #522)
- Engine: at most 8 preview streamers of either codec (the canvas one counted); past it a new target and size shares the nearest stream of its target or its canvas, else is refused with `tooManyStreams` (B301) (PR #520)
- Tests (B387): `scripts/soak.sh` records the stale-frame count per sample and judges it against an allowance per generator change; missed, late and stale frames count from the soak's start, not the engine's (PR #517)
- Tests (B473): `holdUDP` picks a port whose TCP number is free too, so an OSC receiver started on it gets its TCP listener (red once on CI) (PR #524)
- CI (B361): a job on pushes to main runs the race suites (`ReferenceSwapTests`, `TripleBufferTests`) under the thread sanitizer (PR #527)
- Engine tests: no tick returns a ring slot the decode thread may write, over 5000 ticks of seeks and turns (B296, done by #453) (PR #516)
- sACN: a port held at start is bound again by itself within 5 s of coming free, no restart needed (B355) (PR #523)
- Engine: an audio drift correction plays at most about 0.6 % faster or slower (about 10 cents) over seconds, not up to
  3 semitones for a tenth of a second (B445) (PR #518)
- Engine + web: the audio output device is chosen on the Outputs screen's new Audio tab, with the A/V offset
  (`audio.set`, settings.json `audio.device`); a chosen device that is not connected plays nothing and fails the
  readiness item Audio device connected (B4) (PR #528)
- Engine: the render threads no longer wait on the output set, test pattern or edit overlay locks Control holds; they draw what they read last (B309) (PR #532)
- OSC bundles: a timetag more than 1 s ahead runs at once, and at most 256 bundles wait for their time (B312) (PR #519)
- Web: svelte-check 4.7.8 → 4.7.9; TypeScript 7 still outside its peer range (B247) (PR #507)
- Web: a layer whose next selection did not open reads a yellow "Not answering" or "Open failed" and keeps describing the clip it plays, no longer a red "Decoder error" (B370) (PR #509)
- Web + engine: System › Live metrics has a "stale frames" tile and the status bar adds "· N stale" to dropped while a movie layer showed a frame other than its play position; the live document's `metrics` gains `staleFrames` (B384) (PR #511)
- Engine: a movie whose audio track the engine does not read plays its picture without sound, with a yellow Warning and the reason on its layer, instead of failing to open (B471) (PR #513)
- Engine: `/api/library/rescan` takes POST and the operator role and is debounced with the library's file events (one rescan 0.5 s after a burst); the Media screen greys out Rescan below operator (B305) (PR #508)
- Engine: a CITP session holds at most 256 KiB of unsent data plus the answer to one request: above it layer status and stream frames are dropped and the console's next requests wait until it reads (B303) (PR #515)
- Tests (B369): the sACN replug test checks the dropped memberships in the same queue block as the drop, before the path monitor can re-join them (PR #510)
- Tests (B401): the display-halt test waits for the "not running" status, which the loader writes just after it halts the input (PR #512)
- Engine: with a positive `audio.offsetMs` a cut, the end of a dissolve or a pause plays the old sound on until the
  delayed picture changes, instead of a silent gap of about the offset less 11 ms (B472) (PR #514)
- Engine: the LTC audio callback allocates nothing and takes no lock; decoded frames reach the clock through a lock-free ring and a delivery queue (B308) (PR #521)
- Web: svelte 5.59.1 → 5.59.2, runtime fixes (stale derived after a disconnect, effect flushing) (PR #506)

- Docs: the guide audited against main after the stability round: five fixture modes and the Timecode fixture's OSC
  addresses, LTC still frames and frame checks, the timecode restart rule, stale-frame counts, sync slaves at once ends,
  the stopped-twice reason on a layer, `audio.offsetMs`, message limits, the connection cap; known limitations gain
  B409 B426 B430 B440 B445 B446 B470 B471 (PR #503)
- Docs: screenshots retaken for the show mode popover, the refused-command banner, two Patch screen layer groups, the
  content template, and the System screen, Logs panel and tour frame that showed an old engine version (PR #504).
- Release: 1.0.0-rc.19 is on GitHub as a pre-release with the signed, notarized dmg, built from main 59c1f2e
  (PR #501).

## 1.0.0-rc.19 — 2026-11-25

- Docs: the Show screen pictures retaken for the Now button, the next-trigger line and the Start and Layer offset
  fields of PRs #487–#490: `show.png` (README and guide), `screens-show.png`, `show-timecode.png`, `show-timecode-mtc.png`,
  `cue-editor.png` and the show frame of `tour.gif`; the alt texts name the new fields and button (PR #498).
- Docs: design note `docs/timecode-out.md` for the Timecode fixture, the generator clock (a timecode source of its
  own, from a layer's position too), Art-Net timecode out and in (B138 step 1, G26); rows B447 and B448 (PR #492).
- Docs: the guide's LTC and MTC setup steps name the two timecode routes without a cable, LTC over Dante or AVB as an
  audio input and MTC over a network MIDI session (PR #497).
- Docs: the Patch screen pictures (README, guide, tour) retaken for the Timecode fixture in the Machine group and the
  typed universe fields (PR #499).
- Core: `ArtTimeCode` (Art-Net timecode, OpCode 0x9700) is encoded and parsed, with its Type byte mapped to the
  timecode rates and out-of-range fields refused; the engine's Art-Net listener ignores it until the Art-Net timecode
  source lands (`docs/timecode-out.md` step 1). No behaviour change (PR #494).
- Console: a **Timecode** fixture (8 channels, one per Mac, optional) in the channel map, the GDTF and the OSC
  address map (`/fanous/timecode/<key>`), with a resolver like the Master's, so cues and the console can set it;
  nothing reads it yet (`docs/timecode-out.md` step 2) (PR #496).
- Timecode: an LTC input whose audio device drops, changes its sample rate or loses the default input opens again by
  itself; an input that found no device opens when one appears, and one that fell back to the default input takes its
  named device when it comes back; before, the chase froze and the triggers stopped until the Timecode switch was
  turned off and on (B280) (PR #495).
- Show screen: a **Now** button next to a cue's Trigger puts the timecode showing on the Timecode panel in the
  field, with its rate, so a trigger is set at the moment instead of typed (PR #487).
- Show screen: the Timecode panel names the next cue a trigger fires and the seconds until it, counted from the
  time showing (PR #488).
- Show screen: a **Start (hh:mm:ss:ff)** field on the Timecode panel shows the Offset as a timecode at the current
  rate and takes the time the show timecode starts at, so an hour is typed as `01:00:00:00` and not counted in
  frames (PR #489).
- Show screen: a **Layer offset (frames)** field on the Timecode panel sets a layer's own chase offset on top of the
  project Offset (`timecode.set /layerOffsets/<n>`, which had no field) and lists the layers that have one (PR #490).
- Timecode: the LTC chase and LTC cue triggers are on the frame, no longer one frame late (B290). An LTC frame's address
  is decoded when its sync word ends, as the next frame starts; the clock took it as the time at that moment. A still
  frame keeps its own address, and a deck that parks no longer fires the cue after the still frame a second time on play
  (PR #459).
- Timecode: three MTC fixes (B292). A full-frame locate holds the clock at the locate position, Locked, until quarter
  frames run again, and fires no cue; it was taken as running time, so a chasing layer played on and froze 2 s past it,
  and a locate up to 5 s forward fired the cues it passed. With All sources, one source drives the clock (the first to
  send, until it is unplugged or silent for the Freewheel time, half a second at least) instead of every source in
  turn. SysEx longer than a full frame is dropped instead of growing the buffer (PR #467).
- Timecode: LTC frames are checked before they move the chase or fire a cue (B291). A frame must be in range for its
  rate and continue the previous one; a start or a jump needs even word parity and a second frame to confirm it, so
  one corrupted frame no longer jumps the chase or fires a cue early; a sender parked on a still frame holds the chase
  there, Locked. A dropout or a restarted sender keeps the last
  detected rate instead of 25 fps for eight frames, and a gap no longer throws the bit timing off for seven frames
  (PR #463).
- Library: the thumbnailer makes one thumbnail at a time (B358). While the library root was replaced, the old index's
  probe thread and the new one's could both write its single-writer parameter buffer and run a compositor on it at
  once; a lock in `Thumbnailer.make` serialises them (PR #477).
- Docs: the README link row gains a "Project page" link to the project's page on timdebruijn.nl (PR #493)
- Sync: a clock packet with a position, rate or fps no real clock has is a decode error (B316). A position near 1e300
  made a slave's offset NaN, and that one number made every live message "{}" and every live patch `ops: []`; the
  receiver now refuses an fps that is not a normal number up to 10 000, a position beyond ±1e9 frames and a rate beyond ±1e6, and a non-finite
  number in any document encodes as null. The packet layout is unchanged (PR #464).
- Sync: a slave's arrival time is the kernel's, and a duplicate or reordered packet no longer replaces a newer one
  (B317, B318). The receiver stamped `receivedAt` in its handler on a default-QoS queue, so a busy Mac made the master
  look up to 15 ms late (loopback, all cores busy; now at most 3 ms), and a packet arriving behind a newer one from the
  same machine overwrote it. The receiver now reads `SO_TIMESTAMP_MONOTONIC`, drops a tick it has seen or one up to 256
  behind, and its queue and each HTTPS connection queue run at `.userInitiated` (PR #471).
- Playback: the decode threads run at `.userInteractive`, as ADR-0002 says, not at the control plane's `.userInitiated`
  (B319); the HAP chunk pool follows its decode thread. No difference was measurable on a 1080p ProRes clip under load
  (PR #475).
- Sync: a slave no longer shows the frame past a once clip's out point (before its in point in reverse), or past a
  bounce's turning frame, for a tick (B383). The slave extrapolated the master's last moving tick by rate × age without
  knowing the in and out points; a master in a once mode or a bounce now sends rate 0 while its clock shows the end
  frame it moves towards. The packet layout is unchanged; a loop's wrap is B426 (PR #478).
- Library: writes under a name the library does not list (an upload into `_incoming`, an ingest temp file,
  `_originals`) start no rescan, and a rescan that finds no change keeps `scannedAt` (B329). Each rescan stamped a new
  `scannedAt`, so every client on Layers, Outputs and Media refetched the whole `/api/library` about once a second for
  the length of an upload or an ingest (PR #465).
- Library: the cache file is written every 200 probes or 2 s, when the probe queue drains and at stop, not after every
  probe, and not in show mode (B328). Each write holds every entry, so a write per probe was quadratic: 500 new files
  wrote 500 files and 27 MB, now 3 and 0.24 MB. Entries and thumbnails of files that left the library are pruned (PR #469).
- Library: in show mode a new file is probed without a thumbnail, so it plays but runs no thumbnail compositor and
  decode on the shared GPU queue (B325); the rescan when show mode ends makes the thumbnails. A bulk copy into the
  library during a show made one per file (PR #474).
- DMX: readers no longer hold the DMX queue for work that grows with the patch (B285). The live snapshot formatted every
  parameter inside its sync (1.0 ms at the limits); it now copies there (35 µs) and formats after. An unchanged OSC value
  no longer publishes (0.12 ms each: a 64 KiB bundle of one message cost about 0.5 s), `GET /api/live` is served from the
  live feed's last snapshot, the DMX monitor looks a universe up once per tick, and a connection holds at most 16 DMX
  streams (PR #470).
- Show control: a cue GO no longer waits behind work on the control queue that grows with the project (B286). Welcomes
  and snapshots were redacted and encoded there (68 ms for a 1.6 MB show), so 20 clients joining held a GO for 1.4 s;
  they are now encoded off it, one at a time, OSC and MIDI GO, back and goto skip the control queue, and
  `project.snapshot` writes its file off it. The same GO now waits 0.004 ms (OSC, MIDI) or 0.05 ms
  (WebSocket) (PR #480).
- Feed and CITP: a layer's position is read from a frame number the compositor publishes every tick instead of from the
  playback the tick swaps, a data race of the B273 class (B356) (PR #473).
- Media: a movie whose header claims more than 1000 fps is unreadable in the library, refused by a layer and fails its
  ingest, and the playback audio reader refuses a sample rate outside 1 Hz–768 kHz (B336) (PR #485).
- Library: a file whose open on a layer, or whose decode as an image mask, stops the engine is listed as unreadable after
  the second such stop, like a file that stops the probe (B267); a layer selecting it shows that reason (B348) (PR #479).
- Control channel: "Resync audio" (16–23) re-seeks the layer's audio to its clock and "Clear error" (24–31) clears the
  layer's error and opens a selection the layer shows nothing for again (a failed open, a missing number), each once on
  the tick the band is entered (B363). Both were
  parsed and handled nowhere (PR #468).
- Outputs: an output's region is clamped to 16384 px wide and high (at project load, and a larger value sent by
  `output.set` is stored as 16384, not refused), and the preview size is computed without integer overflow; a region height of 2^59 was accepted
  and trapped the engine when its preview opened (B339) (PR #476).
- Preview: the canvas, output and layer previews skip a frame while 4 are still waiting to be encoded, so a stalled preview
  queue no longer piles up pixel buffers allocated on the compositor thread (B302) (PR #482).
- Network: a WebSocket frame or message may be 4 KiB before `hello`, 64 KiB for the monitor role and 4 MiB for the
  roles behind a password (was 16 MiB), all connections
  together hold at most 64 MiB of unfinished messages, and a CITP message may be 1 MiB (was 16 MiB) (B368) (PR #484).
- Audio: the mix reads each layer's clock at the time its buffer is heard, the buffer's host time plus the output
  device's latency, not at the start of the render callback (B406); the audio came late by the output path, about
  28 ms on MacBook Pro speakers. The latency is logged when the device opens (`audio output opened`). settings.json
  `audio.offsetMs` (±200 ms, positive plays the sound later) covers a display's own lag. The decoder reads its clock
  with the same lead, so an output with a long latency (AirPlay, Bluetooth) plays (no longer silent), compensated by
  the latency the device reports. With a positive offset a retrigger plays the old clip on until the picture changes
  (PR #458).
- Playback: a bounce turn or a switch to a reverse mode no longer freezes the layer for about ten frames, and a loop
  with in and out points no longer repeats a frame at every wrap (B293). The ring held frames on the old side until the
  clock was `capacity + 2` frames past them; the decoder now turns at a bounce's ends and reads a loop across its wrap
  itself, the playback pops the old leg's frames behind the clock, and a full ring without the clock's frame (a mode
  switch, a turn above about 1.2x, a short range) drains at once, holding the playback's own picture (B386) for one
  tick (PR #472).
- CI: a push to a pull request cancels the queued or running jobs of its earlier heads; main's runs always complete (PR #491).

- Docs: four vendor claims in the feature-gap survey corrected against the vendors' own pages (Eos video streams only from 3.3.5
  and no CITP in ETC's protocol list; Avolites NDI removal is temporary, return unverified; grandMA3: the manual documents
  no CITP, MA publishes no full protocol list), and the README, guide and backlog lines that repeat them (PR #486)
- Docs: the owner's four decisions on the 3D pixel-mapping note (`docs/pixelmap-3d.md` §6, row B407): z up with
  the up axis a project setting, CSV and OPC import both, the height map on its own canvas, order atlas, kinetic,
  project (PR #483)
- Show control: a GO from the browser no longer waits behind the readiness checks of a `show.mode` sent just before it
  on the same connection (B287). The checks ran on the connection's queue, up to about 12 s; an entering `show.mode`
  now runs on a queue of its own and its ack still comes after the checks, so the GO's ack can come first (PR #466).
- Cues: a held cue value is stamped when a fire or a fade step changes it, not on every tick (B288). Every timecode
  frame and every GO restamped all held values, so under latest change wins a console fader (under highest value wins
  on folder, file and modes), and under every setting but Console only a UI slider or MIDI control, lost a parameter a
  cue had set at the next frame or GO. It now keeps it until a cue that holds that parameter fires again; releasing a
  UI or MIDI value gives the parameter back to the cue (PR #462).
- Docs: a design note for the pixel mapper in three dimensions and for pixels on winches (`docs/pixelmap-3d.md`,
  row B407): a point list with x/y/z per LED, three sampling modes, a height map for kinetic groups, and what
  changes on the wire when Fanous sends Art-Net/sACN (PR #481)
- Timecode: changing the Offset, a layer offset or the Freewheel time no longer restarts the timecode input and clears
  the clock, so a chase no longer freezes and jumps on each nudge; a change of Source, Device, Channel or the switch
  still restarts it (B289) (PR #460).
- Audio: a layer's audio clock is stamped with the tick's target, the time its frame is shown, not the time of the
  tick (B320); its clock ran that lead (about 16.7 ms at 60 Hz) ahead of the picture. The decoder never takes its
  clock before the target, so a cue to an in point plays nothing from before it (PR #457).
- Audio: a drift correction is spread over the callback instead of a hard drop or repeat (B321). Up to 2 ms more or
  fewer of the ring is resampled by linear interpolation over the whole callback, so the waveform has no jump; the
  old cut of up to 96 frames clicked on every correction (PR #461).
- Playback: the frame a layer keeps showing across a seek is the playback's own, exchanged with the drained ring
  slot, not the slot itself (B386). After the ring drained,
  the decode thread could refill that slot with the frame after the seek while the compositor was still drawing it in
  the same tick: a wrong label and a replaced texture under the GPU, and a HAP frame, decoded in place into its pool
  texture, changed pixels. The playback's own held frame now exchanges pictures with the drained slot, pool texture
  included (the movie's pool has one texture more than the ring for it) (PR #453).
- Playback: a chased or sync-slave layer's first frame is its clock's frame (B404). The hand-off asked the decoder for
  the in point (the out point in a reverse mode), and the swap tick moved the clock to the timecode or the master's
  position, so the cut showed a frame of the in point; a slave with a reverse play mode also filled the ring backwards
  under a forward master. The hand-off now sets the clock as the swap tick will and asks for that frame and direction
  (PR #456).
- Playback: a file's first frame is its start position (B294). The loader asked the decoder for frame 0 at start,
  before the compositor's hand-off asked for the in point and the direction, so a cut to an in point flashed the last
  pre-decoded frame (3 at a ring of 4) and a reverse mode showed frame 0 for about ten frames. The decoder now decodes
  nothing before the first request; a chased or slave layer's first request is still the in point (B404) (PR #452).
- Dependencies: swift-log 1.17.2 (two patches: `MultiplexLogHandler.metadataProvider`'s setter replaces the
  initializer's provider, raw-identifier module names in `Logger.currentModule`; neither is used here) (PR #454).
- Dependencies (web): svelte 5.59.1, @sveltejs/vite-plugin-svelte 7.3.2, vitest 5.1.2; `npm run check`, `npm test`
  and `npm run build` unchanged (PR #455).
- Playback: a scratch texture answered for a playback that was retired meanwhile goes back to the loader (B402). The
  compositor dropped the answer box's reference on the render thread, which could be the playback's last: its deinit
  and the textures' release then ran there. The playback now adopts the answer and is handed back to the loader, which
  releases it on its own thread (PR #451).
- Tests: copies across the engine suites share one helper each (a loader rig, texture bytes, a CPU stopwatch, a
  started ingest queue, command refusals, a decoded RGBA still), and a test that printed allocations without asserting
  them is gone (PR #449).
- Cleanup (fourth over-engineering audit): Core keeps what the engine uses. The sACN and masked WebSocket
  builders move to the tests, `ArtNet.parse` returns nil for every opcode but ArtPoll and ArtDmx,
  `Patch.collisions()` and parameters nobody passes go, `GDTFExporter` lists shared attributes once;
  `bundle.sh` drops `CONFIG`, `WEB_BUILD` and the unread entitlements copy. Wire formats and the GDTF file are
  byte-identical (PR #448).
- Cleanup: `/metrics` no longer has `preview.streamers`, the per-streamer B99 counters (a JPEG encode that hangs
  for 3 s is still logged); `fanousd reset-tls` no longer looks for login-keychain leftovers of the Phase 0–2
  development builds (2026-10-22/23, before the Phase 3 amendment);
  the HTTPS and CITP servers share one refusal log line, the state store and the preview share one wire JSON
  encoder, and the upload sink and route, the slice canvas remap, the sync counters and the log metadata suffix
  are written once (PR #447).
- Cleanup: the render, media and audio code loses the scene file's `frameLatency`, the `FANOUS_LINK_MAIN` switch, the
  write-only compositor logger and display-link counter, and a few duplicated expressions; the layer rotation is built
  from quaternions (same order, within 3e-7) (PR #446).
- Cleanup: the web UI drops two one-caller helpers (history, popover text), the snapshot's role and caps copies, a
  duplicate lock, an unused colour and dev-proxy entry, and shares the Slice picker, the tab buttons, the point clamp,
  the live-input dot and the 24-hour clock; nothing on screen or on the wire changes (PR #445).
- Sync: a slave's audio reseeks when its master is retriggered (B395). The slave's clock followed the jump at
  once, but its audio was nudged towards the new clock 2 ms per callback (a jump of 20 to 100 ms; under 20 ms
  the lead stayed) instead of reseeked like the master's own. A locked tick that moves the clock by more than
  the 20 ms tolerance, in host time and in target time both so a late slave tick is none, now signals the jump to the channel (PR #444).
- Audio: one producer at a time on a layer's channel (B397). A file cut in, or dissolved in while a dissolve
  runs, can get the channel of the playback retired in the same swap, whose decode thread may still be inside a
  fill (a sample read can stall, B391); the two threads then wrote the same ring and the old file's samples were
  heard as the new one's. The hand-over now names the new producer, a fill from any other producer is ignored, the
  new producer's first fill is skipped until a fill in progress has returned, and each segment carries its
  producer, so the callback plays only the owner's and the new file starts the ring over (PR #441).
- Release: 1.0.0-rc.18 is on GitHub as a pre-release with the signed, notarized dmg, built from main 62ba63d
  (PR #440).

## 1.0.0-rc.18 — 2026-11-24

- Engine: a layer's two audio channels are given out when a file goes on air, not when it is loaded. A loaded file that
  was replaced before it was shown skipped a channel, so the next file could land on the channel the current file still
  played on: in a dissolve both then fed and steered one channel, and a late stop of the retired file could silence its
  successor for a tick (B399) (PR #438).
- Engine: a layer's next file no longer plays the previous file's sound. A layer's two audio channels alternate between
  its files, and a channel kept the ring of the file before; when that file had stopped within 100 ms of where the
  new one started, its frames played first and the new file's sound ran late by up to 250 ms for the whole clip. The
  channel now starts over when the swap hands it to the next file, and from a retrigger or hand-over until the new
  segment exists the callback plays nothing of the old ring (B396; found with it, open: B399, a channel a replaced load skipped
  can be shared in a dissolve) (PR #437).
- Engine: a sound that drifted from its clock is corrected onto the clock, not only back inside the ±20 ms window.
  A lag of 20 to 100 ms (a stall, an output device that restarted while the layer played) was dropped 2 ms per
  callback until it was just inside the window and then kept 18 to 20 ms of it for the rest of the clip; the
  correction now runs until the audio is on the clock, an underrun starts one for the frames it missed, a resume
  that finds the sound ahead of the clock waits for it instead of keeping the lead, and a retrigger within 100 ms of
  a start reseeks like any retrigger (the compositor tells the decoder), so its sound starts on time instead of
  being repeated towards the clock (B394; found with it, open: B395 a sync slave's master retrigger, B396 a channel
  that keeps the previous file's ring, B397 two producers on one channel during a dissolve) (PR #436).
- Release: 1.0.0-rc.17 is on GitHub as a pre-release with the signed, notarized dmg, built from main f32b202
  (PR #435).

## 1.0.0-rc.17 — 2026-11-23

- Engine: a layer's sound starts on its clock. The first render callback came 28 to 35 ms after the decoder seeked at
  the clock (the output device was still starting), and the ±20 ms sync window then kept 18 to 20 ms of that lag for
  the whole clip, with 4 to 8 corrections at the start; the first callback of a segment (a start, a retrigger, a
  seek), and the first after a pause, now drop straight to the clock, so those first frames are never heard instead of
  late. Measured: 0 corrections and a largest drift of 1.4 to 6.1 ms in 20 s runs (B393; a jump that is not a new
  segment still settles at the window's edge, B394) (PR #433).
- Release: 1.0.0-rc.16 is on GitHub as a pre-release with the signed, notarized dmg, built from main dddebc3
  (PR #432).

## 1.0.0-rc.16 — 2026-11-21

- Engine: ProRes decoding stalls once, for about 60 ms inside VideoToolbox, the first time the process holds about 1
  GB of decoded frames; a picture swapped in at that moment drew an older frame for a few ticks. The engine now passes
  that mark by itself at its start when its library holds a ProRes movie (a decoder warm-up: half a second longer to
  start, with 1.5 GB of memory held and let go; not on a Mac with less than 16 GB), so the first dissolve does not
  meet it: 8 layers in permanent dissolves pass 9 of 9 bench steps with 0 stale frames, where most failed on their
  first switch. `fanous-bench` runs the same warm-up before its first ProRes step (B389; what it does not reach is
  B392) (PR #427).
- Docs: what is behind the stale frames of a 16-layer display run (B391). A traced 2-minute run drew 69 within 1.6 s,
  and in those 1.6 s every slow decode (686, most of them on 12 of the 16 decoders) spent its time inside the call
  that reads the sample from the file, not in the VideoToolbox decode. What holds that call up is not measured (PR
  #428).
- Docs: the benchmark rows that had not been measured since the playback fixes (B390): the six headless ramps again
  (16 layers at 1080p60 and 4K30, 6 at 4K60 for both codecs), blur + edge, the GPU cost per effect, both effect slots
  on 16 layers, dissolves, ingest and audio with the one-hour drift soak. New row B393: a layer with sound runs 18 to
  20 ms off its clock in most runs and is corrected 4 to 6 times. The runs on a 4K display and DMX→photon stay open
  (PR #429).
- Docs: what the block behind the stale frames of a first dissolve goes with (B389): the number of ProRes decoders in
  use at once, the first time it is 14. 22 traced bench steps on a quiet Mac: none with up to 13 (4 to 6 layers in
  dissolves, 9 to 13 layers started together), the block with 14 to 16 (7 and 8 layers at their first dissolve and at
  no later one, 14 to 16 layers at their start). Session, decode thread and ring rise together and are not told apart.
  Whether decoders used once at engine start take it away is not measured (PR #426).
- Docs: what the stale frames at the first dissolve after a start are (B389). A trace of 13 bench steps shows 14 to 16
  of the 16 ProRes decoders blocked together for 46 to 59 ms inside one VideoToolbox call, 40 to 65 ms after the first
  switch of every step; an incoming picture whose decoder was not ahead yet shows an older frame for 1 to 3 ticks, at
  less than 5 % of a 2 s dissolve. Later switches had none in 12 steps and slow decodes again in one. HAP Q showed
  none in three steps. What sets it off is not measured (PR #424).
- Docs: the benchmark guide says that a test process left running since 2026-11-18 10:18 kept about one core busy
  during the runs re-measured on 2026-11-18 and 19 (1684 minutes of CPU in 1702; found 2026-11-19) (PR #425).
- Docs: the stale frames of permanent dissolves sit at the first switch after a start (five of six runs: one run of
  1 to 3 ticks on one or two layers, none at the later switches); the 101 stale frames of one display run did not
  come back in four more runs (B389, B391) (PR #423).
- Bench: a step with stale frames reports them per layer and as runs of consecutive stale ticks, in the output, the
  report and its JSON (`staleByLayer`, `staleRuns`): which layers, when and for how long on end; `scripts/bench.sh`
  shows the line (B391) (PR #422).
- Docs: the display runs on the built-in panel are measured again with the stale-frame criterion: 16 layers at
  1080p60, invert + tint on 16, dissolves on 8 and blur + edge on 5 hold, 4 and 5 ProRes 422 HQ layers pass at
  4K60, and one of two 2-minute runs of 16 ProRes layers drew 101 stale frames (B391) (PR #421).
- Docs: the layer counts are measured again with the stale-frame criterion and the repaired playback (B375):
  16 layers hold at 1080p60 and 4K30, 4K60 is 5 ProRes 422 HQ or 6 HAP Q layers, blur + edge on every layer is 5
  layers at 1080p60, and permanent dissolves on 8 layers now and then draw a stale frame; `fanous-bench` runs the
  engine's ring of 8 at every size (it used 6 up to 2000 px width) (PR #420).
- Engine: a movie layer queued with a frame other than its clock's is counted: `/metrics` has `staleFrames`,
  `totalStaleFrames` and `layerStaleFrames`, and `fanous-bench` reports stale frames and fails a step on any (B371)
  (PR #419).
- Docs: the hardware table has the M6 (tier 1 Base; three external displays on the Mac mini and 153 or 170 GB/s
  memory bandwidth, from Apple's Mac mini tech specs; the ProRes engine count is not stated there) (PR #418).
- Release: 1.0.0-rc.15 is on GitHub as a pre-release with the signed, notarized dmg, built from main 074d960
  (PR #417).

## 1.0.0-rc.15 — 2026-11-18

- Engine (B372): a playing movie layer shows the frame its clock is on, at every rate. The frame is picked from the
  whole decode ring, so the layer catches up after a skipped or unseen tick and keeps up at two or more frames per
  tick. The clock's frame turns over 11/24 of a frame before the frame starts (it rounded down), so at matched rates
  (60p on 60 Hz) it no longer repeats and skips about one tick in four, 25p on 50 Hz plays 2-2-2-2 instead of a mix of
  1, 2 and 3, a bounce shows its end frames, a once-then-black clip shows its last frame, and the tick of a trigger
  shows the first frame. Against the sound the picture was 0 to 1 frame behind and is now 11/24 of a frame ahead to
  13/24 behind; timecode chase shows its frame about 11/24 of a frame (18 ms at 25p) earlier than
  before. A looping clock keeps its position inside the shown frame, so a sync slave agrees with its master at the
  wrap and freeze holds the frame on screen (PR #415).
- Engine (B372), visible to clients: the frame number in the live document (`layers[n].frame`) and CITP's layer
  position read up to one frame later than before, and in a loop's last 11/24 frame the in point where they read the
  out point (PR #415).

- Docs: five findings of the 2026-11-18 stability round that no fix recorded are backlog rows B376 to B380 (the
  check-mallocs Syphon ratchet flake, a stale `welcome` document, slow `UDPFlowTests`, two suites missing from the
  hosted run, a status text the decoder can remove); the rows from B352 on are in id order again (PR #414).
- Engine (B364): a playing movie layer no longer sits on 2 frames of every 11 (with the 8-frame ring): the decode
  thread went back to the requested frame whenever it was ahead of it, so the ring held two frames in turn; it now
  fills the ring with the frames ahead in play direction. The layer advances at most one frame per tick, so after a
  skipped or unseen tick it stays that many frames late until it is retriggered or the ring drains, and at two or
  more frames per tick it stalls and jumps (B372) (PR #413).
- Engine (B272): an Art-Net, OSC, HTTPS or CITP listener that fails (a port another program holds, the network gone)
  is made again on its port 1, 2 and 4 s later and then every 5 s until it listens, logged once per change; the
  failed UDP listener's flows go with it, and readiness shows the live state of Art-Net and, in a new item "OSC port
  8000 available", of OSC (PR #408)
- Engine (B277): a movie or still file opens on a thread of its own, normally 4 at a time and never more than 8
  threads, so a file on a slow or gone volume no longer holds up every layer's media change; after 2 s its layer
  keeps its picture and that picture's status, adds "… is not answering", and takes the next selection, and
  playbacks a layer let go of are stopped meanwhile (PR #409).
- Engine (B273): the output set of a secondary display and of an output preview, the timecode offsets, the timecode
  freewheel and the timecode input the live feed reads are no longer swapped under a reading render or feed thread;
  the render side takes them without waiting, so a mapping drag or a timecode change mid-show can no longer free a
  reference a thread is reading (PR #410).
- Engine (B269): HTTPS takes at most 64 connections per IP address (this Mac not counted) and CITP 8, refusals are
  counted in `/metrics` `refusedConnections`, and both close a connection whose client stopped making progress for
  30 s; a WebSocket must say `hello` within 10 s, is pinged every 15 s and is closed after 45 s without a word or a
  pong (PR #412).
  fills the ring with the frames ahead in play direction. Until B372 the layer advanced at most one frame per tick, so
  after a skipped or unseen tick it stayed that many frames late until it was retriggered or the ring drained, and at
  two or more frames per tick it stalled and jumped (PR #413).
- Engine (B270): an HTTPS connection reads and parses the next request only once the previous response has left, so
  a client that pipelines requests and never reads no longer makes the engine queue responses without bound
  (PR #397).
- Engine (B281): a `project.json` that does not read at start (cut off, empty, another schema) is copied beside itself
  (a hard link without space for a copy) and the engine runs the newest project version that can be restored instead
  of an empty project, also when show mode resumes; the version is saved over the file, and when that save fails the
  damaged file stays until a later save succeeds; a file that cannot be kept aside is never written over (versions are
  still made). The new readiness item "Project file read at start" says when, the project, the version, the kept file
  and what to do, at every start until it is acknowledged as seen (PR #399).
- Engine (B271): DMX state is bounded: sACN universes outside 1–63999 are refused; universes nobody patched or
  configured are capped at 256 held in all, sACN sources at 16 per universe (a higher priority replaces the lowest,
  never the winner), Art-Net sequence state at 16 senders; "DMX receiving" lines come from a budget of 512 that refills
  one per 15 s, and the caps warn once a minute with counts (PR #400).
- Engine (B267): a library file or an ingest job that the engine stopped in twice (a crash, a kill, a power cut) is
  listed as unreadable or failed with the reason and not tried a third time, so a file that stops the engine while
  the library reads it, or an ingest job, no longer stops it at every start; such a still is no image mask. Failing
  moves or deletes no file; a job stopped after its result was in place is done and leaves its original where it was;
  a changed file or a re-queued job is tried again. A decode outside the library (a layer, a mask still cached as
  playable) is B348 (PR #401).
- Engine (B346): cues of a hand-written or imported `project.json` without a UUID id get one when the project loads,
  so a project change no longer drops the current cue and the values the cues hold, and `cue.set`/`cue.remove` find
  them; the file has the ids from its next save (PR #403).
- Engine (B284): when show mode resumes after a crash or Engine › Restart Engine, the cue list is back on the cue
  that was current with the values the cues held, a running fade at its end and no follow replayed; GO and Back go
  where they would have gone (PR #398).
- Engine (B268): the engine sets its open-file limit to 10240 at start, also under launchd (which starts it with
  256; Foundation raises that to 2560 at first use, the ceiling measured) and from a shell (far more), and logs it;
  Art-Net and OSC forget a sender silent for two minutes and keep about 1024 at once (above that only one silent
  for 5 s or more goes) and never more than 4096, so senders that come and go no longer use up descriptors; `/metrics` has `openFiles` (PR #402).
- Engine (B265): decoding a corrupt HAP frame returns an error instead of reading outside the sample (a crash in
  the thumbnailer or on a layer); the vendored `hap.c` checks chunk offsets, sizes and section lengths (PR #392).
- Release: 1.0.0-rc.14 is on GitHub as a pre-release with the signed, notarized dmg, built from main bcdb5f3
  (PR #383).
- Tests (B258): the library root switch test waits on the library queue for the switch to end instead of sleeping
  200 ms, and asserts no switch runs, so only the started count can refuse the entry (PR #384).
- Fix (B220): a file the library cached as not playable is probed once again after an update that rewords the reasons, so an
  old "Cannot Open" no longer stays; playable files keep their cache hit and thumbnail (PR #385).
- Tests (B260): `scripts/test.sh` runs the suite in a fresh temporary `FANOUS_HOME`, so no test engine can write the real install's files (PR #386).
- Docs: the stability review of 2026-11-18 is recorded as backlog rows B261 to B334 (74 rows; read in the code, nothing reproduced yet) (PR #387).
- Fix (B261): a WebSocket `unsub` with an id that is negative or above 2^32 − 1 is ignored like an unknown id instead of stopping the engine; any client could send it after `hello` (PR #388).
- Fix (B262): `timecode.set` refuses a new `layerOffsets` key that is not a layer number as written (`01`, `+1`; a stored one is kept), and a project that already
  holds two keys for one layer no longer crashes the engine at every start: the canonical key wins (PR #389).
- Fix (B263): a command buffer that never started on the GPU no longer traps the render thread when the Mac has been up
  more than 71.6 minutes; frame times in the metrics are clamped and such a buffer books no GPU time (PR #391).
- Fix (B264): a movie whose header gives no usable duration (a timescale of 0 reads as NaN) no longer crashes the engine at the
  library probe and at every start after it; it is listed unreadable with "unknown duration", as is one whose frame count would exceed Int32 (an edit list of 2^32 s), and
  ingest fails both, or a track claiming 2^31 fps, with a reason; an audio loop too long to count in frames is no loop instead of a crash (PR #390).
- Fix (B266): numbers only a hand-edited or foreign project file can hold no longer crash or hang the engine: a cue trigger hour
  past 2147483647, a patch address where the fixture does not fit in the universe, a layer count below 1 or past 64, a negative or
  oversized canvas, a mapping mesh or wall grid past any real size; the file keeps the value, which is ignored or makes the command
  that meets it refuse (PR #393).
- Fix (B295): a HAP file whose width or height is not a multiple of 4 (1366 × 768, 1920 × 1082) plays and gets a
  thumbnail; the decode buffer and the upload count whole 4 × 4 blocks, and a frame that decodes to fewer bytes than its
  track size needs is refused instead of read past its end (PR #394).
- Fix (B337): `--no-network` keeps off the default sync port 8002, which the installed engine owns: a test instance
  binds no sync socket and sends no sync packet there, at start or after `sync.set`; a port other than 8002 named in
  `settings.json` still syncs two engines on one Mac over 127.0.0.1, and an engine with the network on is unchanged
  (PR #395).
- Fix (B340): test runs and test instances (`--no-network`) no longer take the installed engine's Syphon numbers
  (folder 0, 150–169): their Syphon servers stay out of the Mac-wide Syphon directory (no test announces a server, and a
  `--no-network` engine's "Fanous – Canvas" is found by no Syphon app); an engine with the network on announces it as
  before (PR #396).
- Tests (B350): `aRunningFadeReportsNothing` no longer waits to see a 0.3 s fade in flight, which a held-up poll misses (red once on CI) (PR #404).
- Tests (B351): the swift CI job also runs `DMXStateBoundsTests`, `HAPFrameBoundsTests`, `HTTPSPipeliningTests` and `MetricsMicrosTests`, which were added today and ran locally only (PR #405).
- Tests (B354): `cueRunnerResumesTheStateAndReportsChanges` waits for the runner's report and lets the DMX queue run before it reads the report list and the snapshot (red once on CI) (PR #407).
- Tests (B353): the swift CI job (`scripts/test.sh --hosted`) runs the tests one at a time, tests that block or compute for long run off the cooperative pool (`@Test(.offPool)`), the heaviest hosted tests are cheaper, a `waitUntil` that comes close to its deadline says so in the log, and `scripts/test.sh` ends with the ten slowest tests; three CI runs showed no test near its deadline (one was red on the unrelated race fixed in PR #407), where parallel runs had one hold after 9.96 s of 10 (PR #406).
- Engine (B278, B342): a movie frame that does not decode is skipped at once and the decode thread pauses 15 ms, instead
  of the same frame being tried for ever every 50 ms with a log line each time; half a second without a decoded frame
  shows the decoder error on the layer (Layers screen, readiness) until a frame decodes again or the clip changes; the
  skip lines, and the failing, still-failing and recovered lines, each come at most once every 10 s with a count of what
  was held back (a recovered line always follows the failing line it pairs with); a VideoToolbox session that went
  invalid is made again, at most once a second (PR #411).

## 1.0.0-rc.14 — 2026-11-17

- Fix: a trigger text with a long run of whitespace after `@` no longer freezes the cue editor for seconds; the rate part of the trigger regex is linear now (PR #377).
- Web: a show mode entry refused during a library root switch no longer tells the operator to fix readiness checks in
  System; the banner and the Cannot enter show mode popover say the root is being switched and to try again (B239, PR #378).
- Tests (B246): the readiness-run tests' held probes no longer release themselves after 10 s; the library root switch test's missing seam is B258 (PR #379).
- Docs (B253): the PreviewHub fallback test flake, reproduced with injected delays, matches an engine defect: a released
  encoder can go to a younger fallback viewer or a new viewer instead of the oldest; the row holds the interleavings, the evidence
  and two proposals with what each covers (PR #380).
- Release: 1.0.0-rc.13 is on GitHub as a pre-release with the signed, notarized dmg, built from main 53387a2
  (PR #376).
- Tests (B241, B242): an engine that never started writes no show-state file and removes no restart
  marker; it knows both only once it has started (PR #381).

## 1.0.0-rc.13 — 2026-11-17

- Tests (B230): the OSC "Last received" order test sends its probe and burst from one socket; the flake was two new
  UDP flows set up at once, where a few datagrams came out of the other flow's connection, now row B252 and a
  known limitation (PR #374).
- Docs: the dependency register matches `web/package.json` (svelte, vitest, svelte-check row, release dates), the font version and the vendored-code notes (PR #371).
- Release: 1.0.0-rc.12 is on GitHub as a pre-release with the signed, notarized dmg, built from main 5b0bf6a
  (PR #369).
- Web: vite 8.3.5 to 8.3.8 (rolldown 1.2.15 to 1.2.19); the built UI is unchanged apart from a 4-byte smaller script
  (PR #370).
- Dependencies: Playwright 1.64.1 to 1.65.1 (Chromium 156 to 159 for the e2e suite), and its row in the dependency register
  (PR #372).
- Dependencies: swift-log 1.16.2 to 1.17.0; Swift 6.2.3 is now the minimum, as 1.17.0 uses `@nonexhaustive` (PR #373).

## 1.0.0-rc.12 — 2026-11-17

- Tests (B245): the show-mode tests' held readiness checks no longer release themselves after 10 s, so a starved
  CI machine makes them slow, not wrong (PR #367).
- Engine (B243): a project change made less than 2 s before a clean stop (Stop Engine, Stop Engine and Quit,
  Restart Engine, logout) is saved; the flush at stop never wrote anything (PR #366).
- Tests (B240): an engine that never started writes no project file; `scripts/test.sh` no longer overwrites
  the project of an installed Fanous (PR #365).
- Release: 1.0.0-rc.11 is on GitHub as a pre-release with the signed, notarized dmg, built from main 3471202
  (PR #364).

## 1.0.0-rc.11 — 2026-11-17

- Engine: the readiness checks read the library volume for at most 3 s, so a network mount that stopped answering
  reads "library volume not answering" instead of holding the checks and show mode's entry, and checks asked for
  while one runs wait as one (B197) (PR #361).
- OSC panel: the last cue, show or timecode command from OSC or MIDI that the engine refused is shown in red under
  "Last received" ("Refused at 14:02:31: /fanous/show/mode 1, not ready: All outputs bound to their displays + 1 more
  (System › Readiness)") until a newer refusal replaces it, that command is taken from OSC or MIDI, show mode is on
  (for a show-mode refusal) or a minute after its last refusal; the live document carries it as `osc.refused`
  (B210, PR #360).
- Release: 1.0.0-rc.10 is on GitHub as a pre-release with the signed, notarized dmg, built from main 8531e6c
  (PR #359).
- Show mode: a cue go, back or goto from OSC, MIDI or another web client no longer waits for a show-mode entry's
  readiness checks; a show-mode leave from another client or source during an entry wins (B200)
  (PR #362).

## 1.0.0-rc.10 — 2026-11-16

- Library: the needs-transcode reason names what is wrong, the codec ("avc1 is not ProRes or HAP") or the container
  ("apch in .qt: plays only in .mov, transcode re-encodes it"; HAP: "remux it to a .mov on another machine") (B195,
  PR #354).
- Ingest: a job for a file macOS cannot open fails with the library's reason ("AVFoundation cannot open .webm files")
  instead of "Cannot Open", B194 (PR #357).
- Show: `cue.add` and `cue.set` refuse the trigger spellings the cue editor refuses, for example a sign, three
  digits in a field, text after a second `@` or the rate `fps2997df`; projects that hold one still load with the
  trigger armed (PR #356).
- Tests: a repeated show-mode entry while on runs no readiness checks and keeps the acknowledgements (PR #355).
- Release: 1.0.0-rc.9 is on GitHub as a pre-release with the signed, notarized dmg, built from main e99c648
  (PR #353).

## 1.0.0-rc.9 — 2026-11-16

- OSC and MIDI: a cue, show or timecode command no longer holds the DMX (or MIDI) queue while it runs; commands run on
  their own queue in arrival order, so Art-Net, sACN and OSC parameters keep flowing during a show-mode entry's
  readiness checks. A repeated show-mode entry is dropped while one is queued or running; a cue command can still wait
  behind one running entry (B198; B200 open) (PR #351).
- Engine: a show-control command from OSC that the engine refuses logs a warning with the command, the code and the
  reason, at most once per command and code every 3 s with a count of the repeats. In practice that is entering show
  mode while readiness blocks; cue go, back and goto are never refused (B193, PR #349).
- Show mode: a readiness item that starts blocking during the show turns up in the status bar on every screen
  ("not ready: …", a link to System); every check that changes an item, acknowledged or not, logs "readiness changed
  in show mode", and acknowledging logs its own line (PR #350).
- Release: 1.0.0-rc.8 is on GitHub as a pre-release with the signed, notarized dmg, built from main 40400ef
  (PR #348).

## 1.0.0-rc.8 — 2026-11-16

- OSC panel: a "Last received" row wraps (up to three lines) instead of being cut with an ellipsis, so a parameter
  row shows its value in the narrow panel (B199, PR #346).
- Release: 1.0.0-rc.7 is on GitHub as a pre-release with the signed, notarized dmg, built from main 4b5906f
  (PR #345).

## 1.0.0-rc.7 — 2026-11-16

- Show mode: a `show-state.json` older than 2 hours no longer resumes show mode on the same boot either, so a crash nobody
  restarted does not bring show mode back days later (B186) (PR #335).
- Readiness: the Spotlight item's fix hint no longer suggests Spotlight Privacy, which the item cannot read without
  administrator rights (B182) (PR #337).
- Engine: a second `cue.add` without a number is refused with "cue number exists" instead of storing another cue 0
  (PR #339).
- Show: cue.add and cue.set refuse a timecode trigger out of range (hours, minutes, seconds, frames, dropped
  29.97df numbers), and Move up/down names the cue to correct instead of parking a cue at the end when one of the
  two holds such a trigger (PR #336).
- OSC panel: "Last received" lists every message received on a known address, as sent (`/fanous/cue/goto 3`), parameter, media and retrigger messages included; a fader sweep on one address is one row (PR #338)
- Readiness: an acknowledgement drops when show mode is left or, outside show mode, when its item passes a check,
  and Take back (`readiness.unacknowledge`, programmer) withdraws it (B163) (PR #341).
- Readiness: a probe tool (`mdutil`, `tmutil`, `pmset`) that has not exited within 3 s is killed and its row reads
  "unknown" (manual for Spotlight and Time Machine, passing for display sleep), and the 30 s runs no longer hold the live values, DMX monitor or autosave while the tools run (PR #343).
- Library: 18 more video containers (`.webm`, `.mpg`, `.m2ts`, `.ts`, `.wmv`, `.flv`, `.3gp`, …) are listed instead of
  skipped: needs transcode when AVFoundation opens the file, unreadable "AVFoundation cannot open .webm files" when not.
  A numbered one is a CITP/MSEX media element too: its folder's element count changes and later elements shift by one
  (DMX folder/file numbers do not change; an MSEX 1.0/1.1 console keeps its cached list until refreshed) (B161, PR #342).
- Release: 1.0.0-rc.6 is on GitHub as a pre-release with the signed, notarized dmg, built from main 6adbc5c
  (PR #334).
- The System screen's resume banner tells a deliberate Engine › Restart Engine from an unclean stop; the live document carries `show.resumedRestart` (B181) (PR #340)

## 1.0.0-rc.6 — 2026-11-16

- Patch screen: the universe fields of the block line and the fixture editor take a typed `A net.subnet.universe` or
  `S n` and offer the universes in use as suggestions; before, a universe nobody used yet could not be chosen (B191,
  PR #332).
- Media screen: a tile shows Queued with its controls disabled while its own transcode runs; the lookup compared a
  plain path with the file URL the engine sends, so a second Transcode of the same file could be queued (B190, PR #330).
- Show screen: the OSC panel lists `/fanous/project/load` and the read-back addresses (`/get`, subscribe, ack,
  unsubscribe, ping) and says that Last received shows cue, show, timecode and project-load commands only (B176 web
  half, PR #331).
- Docs: `AGENTS.md` tells coding and review agents (Copilot, Claude) where things are, the hard rules, the checks
  before a PR and what a reviewer looks for (PR #329).

- Release: 1.0.0-rc.5 is on GitHub as a pre-release with the signed, notarized dmg, built from main fffe74c
  (PR #328).

## 1.0.0-rc.5 — 2026-11-06

- Tests: the capture renumber test waits for its status like the others, two test warnings are gone (PR #314).
- Fix: a cue trigger with the rate written `@29.97df` or `@29.97ndf` over the WebSocket now fires instead of being stored and ignored; a trigger that does not parse is refused with `invalidArgs`, and the cue editor's hint lists 29.97ndf (PR #317).
- Fix: `GET /api/session` with the shell's Bearer token reports `"role": "programmer"` instead of null; it resolves the role like every other route, token first, then the cookie (PR #322).
- Readiness: a new item **Art-Net port 6454 available** warns when another program holds UDP 6454 exclusively and the engine runs without Art-Net, as the sACN item does for 5568 (B167) (PR #318).
- Readiness: **Display sleep disabled** warns instead of failing for a display sleep timeout, so it no longer blocks show mode; show mode holds the display awake (B180) (PR #323).
- Outputs: an output without a Mode on a display whose refresh is no whole multiple of the canvas rate (a 50 Hz projector on a 60 fps canvas) now gets the judder note on its row and a readiness warning (B173) (PR #325).
- UI texts now match the guide: the refusal hints say "status bar", the Login dialog lists what an operator can do, the MIDI "Learned:" line names its target like the map rows, and the "sync lost" tooltip says the layers keep running at the master's last rate (PR #313).
- The ingest queue shows a job's file name and destination folder decoded ("2 Band", not "2%20Band") (PR #316).
- Patch: when Add layer finds the new layer's place taken, the note names every fixture in the way ("taken by Master, Outputs 1–3"), not only the first (PR #320).
- Web UI: on a phone the status bar's yellow "web UI open" dot carries the word "open" instead of standing alone (PR #319).
- Web UI: the content template's footer text sits on a band of the background colour, so a slice border crossing it no longer strikes it through (PR #321).
- Web UI: an image sequence's tile on the Media screen has a frame-rate field (25 by default, 1–240); the movie is written at that rate instead of always 25 fps (PR #324).
- Cleanup: the web `typecheck` script and the TypeScript 7 preview dependency are gone; `npm run check` (svelte-check) covers the same files on CI (PR #308).
- Cleanup: sACN sync/discovery parsing, the bench shim scripts and two test-only Core members are gone (PR #309).
- Cleanup: the scene-file route to a Syphon server is gone (live inputs 150–169 are the way), the preview and
  thumbnail streamers share one pixel-buffer pool helper, the test-only `Compositor.readbackOutput` moved to the
  tests (PR #310).
- Cleanup: the web UI shares one typed-number parser and the yellow/red styles instead of per-file copies; attribution
  constants live in App.svelte (PR #311).
- Cleanup: the state server and the REST routes share reply helpers, two test-only RoleAuth members and an unused
  restart-marker parameter are gone (PR #312).
- Fix: an image sequence whose frames are not a multiple of 4 wide and high, transcoded to HAP, fails the job with
  the movie path's "HAP needs a width and height that are multiples of 4" instead of crashing the engine (B172) (PR #315).
- Fix: **Transcode** on a library `.mov` that needs one (an iPhone's H.264 `.mov`, a rotated ProRes file) no longer
  fails with "source and destination are the same file": the result keeps the file's number and name and the original
  moves to `_originals/` (B169) (PR #326).
- Dev docs and marketing after the guide rewrite: `DESIGN.md` §11 gets an "as built" list from the API inventory
  (data-protection keychain, no identity import, no per-interface listener, REST mutates and has no project
  export, the protocol sketch's `role` and `result`, the 4-encoder preview limit, the operator and monitor
  commands); §19 and §20 no longer list OSC feedback, MIDI notes/CC and MSC as v1.x; the Phase 8 row says the
  lawyer review is open. `DEVELOPMENT.md` points at the API and OSC references, the ADRs, mapping-ux,
  feature-gaps and hardware; names `test.sh --hosted`, the three streams, the 1 MiB upload threshold,
  `/api/session` with the shell token, and `bench.sh`. `RELEASE.md` §1 says engine tests bind port 0; §8 ticks
  the README box, dates the guide rewrite and says BACKLOG rows are struck, not removed (BACKLOG header too).
  The marketing sheet's honest limits: a notarized dmg exists, 4K60 is 4 layers, no genlock, one stereo mix,
  no text layer, no MIDI output. The OSC comment in `Engine.swift` points at `reference/osc.md`.

- README: a "you need" line and the glossary link under the pitch; the features table adds the Keystone fixture,
  live inputs and multi-server sync and says what GDTF and CITP have not been tested with; the show-day table
  separates show mode from the show lock, names the 23 readiness items, the restart behaviour and the open
  endpoints; the measurements carry their date and conditions per row ("Measured on one machine"), the blend
  figure moves to Mapping as the engine's own test, 4K60 is 4 ProRes layers instead of 6; the pipeline picture
  from the guide; "Download or build" names the first-launch prompts, the ad-hoc signature of a home build and
  where the certificate fingerprint is; the guide as a reading order; the limitations add genlock, audio and
  29.97 drop frame; Syphon out narrowed to Canvas 1; the nav bar links Getting started instead of How it
  works; "Licence" spelt as the noun (PR #306).

- Docs: every link in the user guide shows the page's title instead of its file name (about 190 links on 27
  pages; the index tables keep the file names and say so in Conventions); the index gets a "Where to start"
  flowchart from the reader's situation to the page (PR #305).

- Docs: `show-day-checklist.md` rewritten (the day before, the Mac settings, before doors, the readiness list with
  how a row reads and what an acknowledgement does, show mode with a flowchart of what comes back after a crash,
  a restart or a power cut, during and after the show); `troubleshooting.md` rewritten symptom-first with flowcharts
  for an unreachable engine, a black layer and a revert, plus a forgotten password; new `reference/readiness.md` with
  every item's threshold, row text, fix hint and whether it blocks; 5 new pictures (the list with failed items, the
  popover, the refusal banner, an acknowledged row, the Save version dialog); the index follows. New rows B180
  (display sleep fails although show mode holds the display), B181 (the resumed banner after a deliberate restart),
  B182 (Spotlight Privacy does not satisfy the item), B183 (a port in use only logged; the second-engine refusal not
  in the log), B184 (logins lost at an engine restart), B185 (no alert when an item turns red in show mode), B186
  (a stale show-mode file resumes on the same boot), B187 (readiness probes without a timeout on the feed queue),
  B188 (a full home volume is only logged); `files-and-ports.md` gets the engine's real path and the backup list
  (PR #304).

- Docs: `show-control.md` rewritten around running the show, building a cue (with a flowchart), fades, triggers and
  follows (the 5-second rule, jumps, the offset that triggers ignore) and timecode (LTC and MTC setup flowchart, a
  state diagram, the states table); new `remote-control.md` (Who controls as a table, the UI, OSC with the subscribe
  handshake as a sequence diagram and the Companion and TouchOSC recipes, MIDI Learn with a flowchart, MIDI Show
  Control as a decision table, CITP/MSEX); `multi-server.md` rewritten with the setup first and a "slave does not
  follow" flowchart; new `reference/osc.md` (every address in and out, limits) and `reference/api.md` (transport,
  roles, REST, the WebSocket protocol with a sequence diagram, all 57 commands, errors, limits), both from the code;
  the folder-0 and UI-control sections of the old show page live in `reference/built-in-content.md` and
  `remote-control.md`; 3 new pictures, `cue-editor.png` and `layers-sync-badges.png` retaken; the index, screen pages,
  `ui.md` (monitor's one command) and `known-limitations.md` follow. New rows B175 (sync lost tooltip), B176 (OSC panel's last-received spelling and
  address list), B177 (`/api/session` ignores the token), B178 (MIDI "Learned:" spelling, trigger hint), B179 (cloned
  install UUID silently breaks sync) (PR #303).

- Docs: `outputs-and-mapping.md` rewritten as the projector-side task page (one output per projector, add and bind
  with the three output states and a hot-plug flowchart, display modes as a table and a show-mode flowchart, canvas
  size, blending two projectors step by step, the eleven test patterns on one sheet, colour, projector walls with the
  wizard flowchart, the wall panel part by part and the seam check as a symptom table and flowchart); new
  `warp-and-masks.md` (which tool as a flowchart, the editor, corner pin, mesh, slices with a three-screen procedure,
  masks, the content template, Show on output with a "why is it hidden" flowchart, Remote from an iPad, mapping
  presets with the console flowchart, the Keystone fixture); 23 new pictures, among them the projector itself with
  Show on output; the index, screen page and cross-links follow. New rows B173 (no judder warning without a Mode)
  and B174 (the content template's footer runs under a slice border); known limitations gain the console limit of
  eight outputs, the lift scaling with the output intensity and displays not locked to each other.

- Docs: `media-library.md` rewritten around the questions a technician asks (what plays as it is, how a file gets in,
  what a transcode changes, what a Mac can play) with three flowcharts; new `live-inputs.md` (numbers, permissions,
  what a camera, capture card, display or Syphon server delivers, LTC input, show-day advice) with two flowcharts; new
  `reference/built-in-content.md` with a picture of every folder-0 generator; 18 new pictures and `inputs.png`
  retaken; links from the index, the glossary and the screen pages follow; the folder-0 section of
  `show-control.md` stays until that page's own PR. New rows B169 (Transcode fails on a `.mov` source, measured),
  B170 (the ingest queue shows the destination URL-encoded), B171 (the show lock does not cover library writes),
  B172 (a HAP transcode of an image sequence with frames not a multiple of 4 crashes the engine) (PR #301).

- Docs: `console-setup.md` rewritten as the console-side task page: the four fixtures with the channel facts a
  programmer trips on (non-zero defaults, Master speed, audio at 100 %, retrigger), the standard patch, telling the
  console (GDTF, Patch sheet, universe count) and Art-Net or sACN as flowcharts, universe settings, signal loss ×
  Who controls as a flowchart, changing the patch with Add-layer and collision flowcharts, two consoles with their
  priorities; five new pictures and `universe-settings.png` retaken; links in `how-it-works.md`, `show-control.md`
  and the index follow. The sACN manual test moves to `DEVELOPMENT.md`. New rows B166–B168 (ArtPollReply address
  and MAC, no readiness item for the Art-Net port, the Add-layer note names one fixture), the first two also in
  `reference/known-limitations.md` (PR #300).

- Docs: one reference page per screen under `docs/user/screens/` (Layers, Media, Inputs, Outputs, Patch, Show,
  System): a numbered full-screen picture, every control with what it does and the role it needs, the status
  words and the messages; 31 new pictures and `logs.png` retaken on rc.4; the guide index links them per screen, and
  `ui.md` says Release is greyed under the show lock. New row B165 (sequence transcode fixed at 25 fps) (PR #299).

- Docs: the user guide's foundation pages are rewritten for a lighting technician new to video: a glossary,
  a one-page how-it-works with a pipeline diagram, getting started as six illustrated steps with first-launch and
  "nothing moves" flowcharts, a UI page (status bar item by item, messages, roles, why a control is greyed out), and
  reference pages for files, ports and the command line, keys with their touch equivalents, and known limitations with
  their backlog rows. New rows B159–B164 for code findings of the gap analysis (PR #298).

- Docs: the README's candidate note no longer says "source only, no download yet"; the signed dmg has been on
  Releases since rc.2 (PR #297).

- Release: 1.0.0-rc.4 is on GitHub as a pre-release with the signed, notarized dmg, built from main 178eae5
  (PR #296).

## 1.0.0-rc.4 — 2026-11-05

- Web: a media tile shows its codec, size, alpha and audio as one quiet mono line ("ProRes 422 · 1080p30 · α")
  instead of three outlined badges; only a state ("needs transcode", "invalid name") is still a badge. The cue
  editor's value fade column is 128 px wide, so the "cue fade" placeholder is no longer clipped (PR #294).
- Engine: a client that disconnects while streaming an upload no longer leaves a partial file in `_incoming`; the
  server removes it and logs the peer and the bytes received (PR #292).
- Engine: two parallel uploads with the same name get their own files in `_incoming` (`clip.mov`, `clip-2.mov`):
  the name is claimed with `O_EXCL` when the upload starts, so a refused upload can no longer delete the other's
  queued file (PR #291).
- Engine: OSC over TCP drops a SLIP packet longer than 64 KiB and logs it with the peer, instead of buffering a
  client that never sends END until the engine runs out of memory (PR #288).
- Engine: a refused upload leaves nothing in `_incoming`: `PUT /api/upload/<folder>/<name>` with a folder outside
  1–255, or named `.` or `..` (also percent-encoded), is refused before the body is written (`..` was taken as the
  working directory's parent's name), and an upload refused after it was written (a root change in progress, folder
  full) is deleted. A large body refused before it is written gets 413 "body too large" (the sink can only say no);
  small bodies get the 400 text (PR #287).
- Tests: Core drops 6 tests that asserted nothing the suite did not already pin (an OSC capture loop over a
  directory that does not exist, the Sync markdown and GDTF strings, Sync channel 51 as a whole test, the
  highest-channel arithmetic, the X.509 byte offsets; the packet-size pins moved into the layout test) and pins
  what they missed: the Art-Net and sACN capture directories must not be empty, every parameter has a spec in all
  four modes, the Sync wire row and the certificate's v3 version field, the lookup tables are checked for Keystone,
  and the MIME table for `.wasm`, `.mjs`, `.css` and `.svg` (PR #283).
- Tests: web test cleanup. `layers-media.test.ts` merged into `layers.test.ts` (one `layer()` factory, the
  `layerState` assertions in one place), the tautological `GENERATORS` line and the doubled `transcodeCodecs` check
  gone, the POLICIES copy narrowed to the `line` texts nothing else pins. In the e2e suite two tests that only
  repeated others are gone (second slice, now pinned by the slice labels in the slice-drag test; Spread canvas, folded
  into that test), and the Space and L/Ctrl+Z key tests now also fail when the shortcut is broken
  (PR #284).
- Tests: the sync receiver tests send their datagrams from one socket, in order, fail instead of reading the table
  when the end marker never arrives, and ask for a group's conflict at the conflict's own time: the hosted CI runner
  once stalled past the 2 s freewheel window and the conflict looked expired (PR #285).
- Tests: engine tests that checked a value the code under test had just set now check the result: a decoded movie
  frame is that frame's picture (HAP, HAP Q, ProRes; not only its index), and the timecode chase lands on frame 70
  of a 100-frame movie instead of a still that never chases. The 5.1 fold-down is checked structurally (centre in
  both sides, each surround on its own) instead of by Apple's exact coefficients, once, and the ingest test runs the
  same check on its library file. Removed: duplicates (the screen-input read-back and malloc tests, a second
  triple-buffer stress run, the protocol.d.ts spot check), assertions about the OS (the `NWEndpoint` scope format,
  `hasProResEngine` on the test Mac) and the TLS handshake spike (the state-server fixture now reloads its key from
  DER as a restart does); ClientErrorText builds its `NSError` by hand instead of asking AVFoundation for one; the
  idle-savings print is behind FANOUS_BENCH (PR #286).
- Tests: the engine suite runs in 24.1–24.5 s instead of 41.2–41.5 s (M1 Pro, parallel run); the ingest tests, before
  32.5–32.6 s in one serialized suite, now run as two serialized suites beside each other (`IngestQueueTests` 12.7–13.1 s,
  `IngestPictureTests` about 17 s in a full run): the HAP Q leg of the ingest test transcodes 4 frames
  instead of 20, the H.264 test sources fill their pattern frames 16 at a time in parallel (an 1800-frame source spent
  11 s on it in one thread), and the five picture tests are a serialized suite of their own (`IngestPictureTests`)
  beside it. Fully parallel, the ingest tests hung once in three runs with every pool thread in an `AVAssetReader`
  read, so both suites stay serialized (PR #290).
- Tests: the engine's network tests no longer probe a free port and bind it a moment later (another process could take
  it in between, "Address already in use" three times on 2026-11-04): the sACN, Art-Net, OSC and sync receivers and the
  sync catcher bind port 0 and the tests read the port the kernel gave (`SACNReceiver.start` and `SyncReceiver.start`
  return it, `ArtNetReceiver.boundPort` and `OSCReceiver.boundUDPPort` once listening); the sACN bind-failure test holds
  its own port-0 socket. No change to the production ports (PR #289).
- Tests: the REST routes moved out of `Engine.start` into `RESTRoutes` (same routes, statuses and bodies), and a
  table test pins their role gates without a GPU or a socket: who gets 403 on `/api/ingest`, uploads,
  `/api/library/folder` and `/api/logs`, the redacted `/api/library` root below operator, `/api/login` 405/400/401
  and the sixth attempt in a minute 429, thumbnail names that would leave the cache, and the ungated routes. It runs
  on CI; the state-server test now logs in through the real route instead of a copy (PR #282).
- Fixed: a WebSocket client that started a new text or binary message while a fragmented one was open had it
  delivered with the fragment still open, or replaced the fragment; it now gets close 1002 (RFC 6455 §5.4). A
  browser on an IPv6 literal (`https://[::1]:8443`) could not open the WebSocket: the Origin check compared the host
  without its brackets. Tests: the trust boundary is pinned: the WebSocket Origin check, fragment reassembly and the close codes 1002/1007/1009, upload names that stay in
  `_incoming`, and the TLS identity files (reload, regenerate on a damaged certificate or a foreign key, modes
  0600/0700). Two known issues are marked: an upload to folder 0 or 256 is left in `_incoming`, and an upload named
  `..` is not refused (PR #280).
- Tests: the 50 Hz cue-fade test requires at least 10 steps instead of 20 (the test saw 19 of about 50 on the hosted
  CI runner once) and now also checks that the fade takes its full second (PR #281).
- Fixed: a `project.json` the engine could not read (damaged, another schema) was replaced without a word: the
  fresh project's first autosave wrote over it two seconds later. It is now kept next to itself as
  `project.json.unreadable-<time>` and the log says so (PR #279).
- Fixed: three parsers on the network boundary took the engine down on one packet: an OSC blob whose padding is
  missing before the next string argument, OSC bundles nested thousands deep (stack overflow), and an HTTP request
  with a negative Content-Length (`-1` reached the body slice). They now reject the message (`truncated`,
  `badBundle` past 8 levels, 400). A fuzz test cuts every sample of every network parser in Core (Art-Net, sACN,
  OSC, CITP, WebSocket, HTTP, sync, MIDI; real captures and encoded messages) at every length and mutates every
  byte; it runs on CI and traps on the old OSC blob code (PR #277).
- CI runs the engine suites that need no GPU, media hardware or display (254 tests: state store, commands, versions,
  roles, servers, sync, OSC, CITP, MIDI, library index, readiness, ...) next to the Core tests: `scripts/test.sh
  --hosted` holds the list; nine GPU tests of four mixed files moved into `…GPUTests` suites in the same file
  (PR #278).
- Tests: the engine test suite drops its repeats (about 290 lines): a `.cleansTempFiles` trait removes temporary files
  after each test, polls go through `waitUntil`, and one shared helper each for the compositor rig, test stores and
  projects, PNGs, movie writing and reading, sockets, the malloc gate and the logger; the same 744 tests assert the
  same things, and the unused `FanousCore`/`FanousEngine` library products are gone (PR #276).
- Changed: the engine's control side has one UDP receiver socket setup (sACN, sync), one pipeline descriptor helper,
  one welcome message, one CoreAudio device list, one cue store and one sync target parser instead of copies; the
  automatic-updates readiness item reads the preference with CFPreferences instead of running `defaults`; the never-sent
  stream kind 4 (metrics) and three test-only StateStore members are gone. No behaviour change (over-engineering review
  2026-11-04, PR #273).
- Changed: `scripts/bench.sh sweep|phase3|drift` runs the benchmark matrices with one preamble and one `run`;
  `bench-sweep.sh` and `bench-phase3.sh` stay as wrappers. `bundle.sh` writes the usage strings once for both
  Info.plists (byte-identical output) and copies swift-log's `LICENSE.txt` directly, failing when it is missing instead
  of leaving it out (PR #272).
- Changed: the layer chip on a Media tile has 6 px between its dot and its word, like every other status
  (was 5 px; PR #268).
- Changed: the web UI drops its over-engineering: one `frames` helper for the e2e WebSocket spies, one `CopyButton`, one
  `zeroGroups`, `fetchLibrary` and `post` helper each, one `LEASE_MS`, parameters and re-exports nobody used, and
  `noUnusedLocals` in tsconfig (PR #269); no behaviour change.
- Changed: the engine's media, ingest, capture, library and preview code drops repeats and unused options: the media
  loader's six change signals are one `changed(_:)` with an option set, the pixel-aspect tag, the online-display list,
  the still decode, the JPEG encode and the upload target are each read in one place, and the playable codec list
  follows the decoder's (over-engineering review 2026-11-04); no behaviour change (PR #270).
- Release: 1.0.0-rc.3 is on GitHub as a pre-release with the signed, notarized dmg, built from main 07ac24b
  (PR #267).
- Changed: less code in Core, the shell and the bench, no behaviour or wire change: CITP `CInf` and `Nack` are enum cases
  instead of one-field structs; one big/little-endian reader in `Bytes.swift` replaces the hand-rolled ones in sACN, OSC,
  the WebSocket frame and the sync packet; zip, certificate and GDTF dates take one UTC calendar call; one channel-map
  builder instead of three; the cue engine returns `CueValue`; one frame-writer loop for both bench generators; the
  unread result of the sACN merger's expiry is gone (PR #271).

## 1.0.0-rc.3 — 2026-11-03

- Fixed: an image sequence with soft edges or semi-transparent areas came out too dark: frames were stored premultiplied
  while ProRes 4444, HAP Alpha and the layer shader take straight alpha, so a pixel (200, 100, 50) at half alpha was
  stored and read back as (100, 50, 25) and darkened again on stage. Ingest now un-premultiplies each drawn frame
  (vImage) for ProRes 4444 and HAP Alpha: it comes back as (200, 100, 50, 128). An opaque codec keeps the edge over
  black, as before (PR #263).
- Fixed: the app window on the Mac came up with the highest role that has no password, not as programmer, although the
  guide says it is always programmer: the shell never passed its token. It now opens the UI with `?token=` from the
  token file on every load (the retries while the engine starts, Start/Restart Engine, Engine › Reload UI, and the
  reloads WebKit makes itself: a crashed page process, Reload or Back in the context menu); the UI keeps it in memory
  and drops it from the address at once, as DESIGN §12 describes. `index.html` is sent `no-store`, so that address is
  not kept in WebKit's disk cache (PR #264).
- Engine: the release build has no compiler warnings in Fanous's own code (the vendored Snappy, HAP and Syphon sources keep
  theirs): the deprecated `String(cString:)` on an array and swift-log's deprecated
  `log(level:message:metadata:source:file:function:line:)` are replaced, and the Swift 6 concurrency warnings on values
  handed to Core Video, VideoToolbox, Network and CoreMIDI callbacks or another thread are settled with capture lists or
  a `nonisolated(unsafe)` whose comment says why it is safe; none was a data race (PR #251).
- Engine: log lines also go to the unified log (subsystem `org.fanous`, the logger's label as the category), so Console.app,
  `log stream` and a sysdiagnose show them next to the system's own; info lines are stored at the default level so they are
  kept like the file's. DESIGN.md §13 named an `os_log` handler that was never built and a 10 × 10 MB rotation; the file
  rotates once to `.1` past 10 MB, as now documented (PR #252).
- Engine: with `FANOUS_SIGNPOSTS=1` the compositor tick, its wait for the GPU, each layer's decode and media opens are
  os_signpost intervals (subsystem `org.fanous`), so Instruments shows them next to the GPU work; off by default, no
  allocation on the compositor thread either way (3.99 mallocs per tick, as before). DEVELOPMENT.md has the command
  (PR #254).
- Fixed: with `FANOUS_LOG=debug` the engine logged each HTTPS request's whole target, so a token passed as `?token=`
  (which the web UI accepts in place of a login) was written to `fanousd.log`; the debug line now carries the path only.
  A log written with debug logging before this can still hold such a token (`/api/logs` serves it to the programmer
  role) (PR #255).
- Docs: the preview's H.264 encoder was measured with VideoToolbox's low-latency rate control: no latency gain (about
  5 ms at 640×360, 10 ms at 1280×720 either way), and the mode picks a different encoder than the hardware one (`h264.rtvc`,
  which does not report hardware use); not taken (ADR-0014 amendment 2026-11-03, PR #256).
- Fixed: ingest to ProRes went through 8-bit BGRA frames, so a 10-bit source (HEVC from a phone or camera, 10-bit ProRes
  sent through ingest) lost its low bits: a 10-bit grey ramp came out 1.8 codes off on average and up to 5. ProRes ingest
  now reads 16-bit RGB (`64ARGB`): within a code (0.14 on average), and faster (360 frames of 1080p60 in 0.5 s instead of
  0.8 s, from ProRes and from H.264). Image sequences to ProRes are drawn at 16 bits per channel too (a 16-bit PNG ramp:
  2.1 codes off on average before, now within half a code). HAP stays 8-bit, as is the format; an odd transform's
  composition stays BGRA (PR #257).
- Fixed: on macOS 27.2 the encoder labels "canvas N", "output" and "preview" allocated on every assignment (they cost
  nothing on 27.0), one allocation per canvas per drawn tick and per preview frame on the compositor thread, and
  `scripts/check-mallocs.sh` was red on main. Every per-tick label is now an `NSString` of at least 12 characters made
  once ("canvas N composite", "output (no output set)", "preview downscale"): 0 allocations each; a drawn tick in
  `MasterIntensityTests` counts 4.01 instead of 5.01 (B117, PR #258).
- Docs: the Motion test (0/113) was described as a bar moving 16 px and stripes 8 px per frame at 1080p; the step scales
  with the canvas height, so at 1080p they move 32 and 16 px per frame (`show-control.md`, the shader comment).
- Added: `fanous-bench samples --dir LIBRARY` writes clips to judge playback smoothness by eye: three 60p looks in folder 254
  and the Motion test's layout as files at 24–60p (ProRes 422 HQ) and 60p HAP Q in folder 255, all seamless 10 s loops
  (`docs/DEVELOPMENT.md`, PR #248).
- Fixed: the release dmg was notarized and stapled but not signed itself, so Gatekeeper's check of the dmg
  (`spctl --type open`) rejected it with "no usable signature" while the app inside passed; `scripts/notarize.sh` signs
  the dmg with the app's Developer ID before notarizing it and checks it with `spctl` at the end (B50, PR #234).
- Fixed: a movie with more than two audio channels played channels 0 and 1 by index, so a 5.1 file's centre (usually the
  dialogue) was silent, or with the AAC channel order (C L R …) the centre and left played as the pair; the player now folds
  the channels to stereo by the file's layout with Apple's matrix (L + 0.7071 (C + Ls), R + 0.7071 (C + Rs), the LFE dropped),
  and ingest keeps the source's channels instead of mixing them to stereo. A file without a layout keeps channels 0 and 1
  (B143, PR #244).
- Docs: the `CAMetalDisplayLink` stall of macOS 27.0.1 was not reproduced on 27.2 (the reproduction and
  `fanous-bench --displaylink` both ran at full rate, one run each); the drawable loop stays the shipping driver and the
  Apple Feedback item is dropped (B8, ADR-0006 amendment 2026-11-03, PR #240).
- Release: 1.0.0-rc.2 is on GitHub as a pre-release with the signed, notarized dmg; the README ("Download or build")
  and getting started point at the Releases page (PR #242).
- Docs: the README and the user guide's known limitations say display hot-plug is checked with one external display
  (PR #228); with two or more it rests on unit tests (PR #246).
- Docs: rough performance runs of 2026-11-03 on the 4K60 display under load: the GPU-time rise since 2026-10-26 is the
  machine's state, not the code (the bench of that commit measures the same today), blur and edge fail at layer counts
  that pass plain (B2), the display path counts a fixed 14 allocations per tick more than headless (derived), decoder
  threads at `.userInteractive` leave the texture misses as they are (B1), and a dissolve on blurred layers allocates
  27–31 per tick, cause not found (new row B148) (B1, B2, B49, DESIGN §4.6, PR #245).
- Changed: the web UI's labels are in sentence case instead of tracked capitals (Locked / Unlocked, "Show mode: on",
  Programmer, No media, Missing file, the column heads); acronyms such as LTC, HAP and GO keep theirs. The shorter words
  let the status bar fit one row from 1416 px wide instead of 1470 (PR #243).
- Changed: the web UI's spacing sits on a 4 px grid, its overlay labels (thumbnail number, duration) share one size,
  its colours come from the app.css tokens (the mapping editor's handles included), the Patch header's three actions
  share one button style and a link styled as a button is no longer underlined (PR #236).
- Fixed: the layer's media line on the Layers screen read "hevc · 1080p25" for an anamorphic movie, where the Media tile
  shows "1440×1080p25" (B146); the layer status now carries the pixel aspect (`live.layers[].pixelAspect`, null for
  square pixels) and the line shows the shown width with it (B147, PR #239).
- Fixed: `POST /api/library/folder` checked for the folder and created it in two steps on a per-client queue, so two
  clients creating one number, or an upload making the folder in between, could end with two folders of one number; the
  check and the create now run under one lock (B141). A create that fails (a read-only root) no longer answers 200 with a
  folder that does not exist: the endpoint answers 500 and an upload 400 (B142, PR #241).
- Changed: a status (DMX universes, readiness, timecode, power, layer sync) is a dot and a word, filled only when red;
  the role badge is the role's text colour on a quiet surface instead of a filled accent pill. With the shorter labels
  of PR #243 the status bar now fits one row from 1383 px wide (PR #259).
- Changed: the web UI's font weights are one step lighter (600 → 500, 700 → 600 for the few that lead) and it uses ten
  font sizes instead of fourteen, none under 11 px but the phone DMX cell; the status bar fits one row from 1380 px
  (PR #260).
- Changed: buttons, segmented groups, tags and outline badges have a quiet hairline edge instead of the strong one
  every button carried (inputs, keycaps, dialogs and a selected row keep it), and the Layers list on a desktop is one
  panel of rows with dividers instead of a bordered card per layer; tiles below 1320 px stay cards (PR #261).
- Fixed: the remote-mode choice on Warp & Slices was not read back on load (always the touch-screen default), and the
  Vite dev server showed a black page; the key was read before it was declared (PR #237).
- Fixed: count captions in the web UI put the plural after a count of 1 ("1 outputs · 1 displays connected",
  "1 layers", "1 frames seen" and others) and the Media header said "2 invalid name"; every count string now goes
  through one `plural` helper (PR #238).
- Docs: every screenshot of the user guide and the README and the tour GIF are retaken for the web UI's new look
  (PRs #236, #238, #243, #259, #260, #261), on a demo engine as before (PR #262).
- Performance: a layer with Blur or Edge is first converted into its media's scratch texture and its taps read that
  RGBA directly, the blur at a mip level matched to its radius; a blurred ProRes 1080p60 layer went from about 2.3 ms to
  0.9 ms of GPU time and an edged one from about 1.6 ms to 0.3 ms (derived from 4-layer frames in an A/B under load),
  plain layers are unchanged, and the blur reads a smoother picture at large radii (B2, DESIGN §4.3, PR #253).
- Dev: the web build tools move to svelte 5.57.3, vitest 5.1.0 and svelte-check 4.7.8 (the latest releases on 2026-11-03;
  nothing of them ships in the app) (PR #266).

## 1.0.0-rc.2 — 2026-11-03

- Fixed: the strobe effect's phase jumped once an hour (up to half a cycle, a visible hiccup at low rates) when the shader
  clock wrapped at 3600 s; it wraps at 255 s now, a whole number of cycles for every one of the 256 rate steps, so the phase
  is continuous across the wrap (B11, PR #183).
- Fixed: a ProRes file with some very small frame sizes (64×48, 256×64 and 320×16 among them) failed to open with VideoToolbox
  −12910, as the hardware decoder refuses those sizes at session creation; the engine now falls back to the software decoder
  for such a file and logs that it did (B5, PR #185).
- Fixed: a Rec.601-tagged source (SD material) ingested to ProRes came out with 15–40 codes of colour
  error on saturated colours: the reader copied the 601 tag onto the RGB frames and the writer coded and tagged the file with it,
  which the layer shader (Rec.709) then misread. Ingested ProRes is now coded and tagged Rec.709 by name. Files the engine plays
  without ingest keep the 709 reading (B21, PR #184).
- Fixed: a layer's error text, the readiness "decoders" detail and a library item's reason could carry the file's full path
  to the monitor role when the error came from AVFoundation (its text prints the file URL); those texts, and the canvas and
  ingest error texts, now use the error's `localizedDescription`, while the engine's own error texts are unchanged (B25, PR #186).
- CI: the seam-check lease e2e waits 6 s (three renewals) instead of 3 s for a renewal to be sent; at 3 s none came once
  in 88 CI jobs (PR #190).
- Tests: a cue fade is measured end to end in the engine, go → `CueRunner` → `DMXStore` → the published Layer 1
  intensity: a 1.0 s fade shows its first step about 1 ms after go and is full after about 1003 ms, in 51 steps 20 ms apart,
  also in a parallel run and under load; nothing past the snapshot (no photon probe) is measured (B43, PR #195).
- Fixed: a CITP console that sends no `CInf` (MSEX 1.0/1.1) got neither `SInf` nor layer status; a session still without
  a version 2 s after connecting is now taken for MSEX 1.0, gets an unsolicited 1.0 `SInf` and `LSta` at 4 Hz, and a later
  `CInf` still negotiates the version (B78, PR #194).
- Changed: CITP/MSEX libraries and elements are numbered as 0-based contiguous indexes in folder/file-number order, as
  MSEX 1.2 defines them, with the folder or file number (the DMX value that selects it) in the DMX range; `GEIn`, `GETh`,
  the request filters and `LSta` use the same indexes (B78, PR #198).
- Fixed: the browser preview of an output whose aspect differs from the preview's drew the black-lift feather on the y axis
  with the x axis's scale; each axis now has its own (B56, PR #191).
- Changed: a layer showing a static generator (grid, colour bars, …) or the clock no longer makes the compositor redraw the
  canvas every tick; between changes the canvas is reused like a still, the clock redraws once a second (B56, PR #192).
- Changed: on a phone the status bar took five rows, a third of the screen. With a fresh engine it takes three now: the
  badges with the role, the numbers (fps, dropped, clients) with undo and redo, and the universe pills; the frame time and
  the auto-version item are left out there (System carries both), as are the keyboard-shortcuts button (the ? key still
  opens the list), the app name and the outputs item while they render. Desktop looks the same (PR #201).
- Changed: the selected layer's channel list (about 50 rows in the layer panel) starts closed on a phone, behind its
  "Showing all … channels" line, which is now the disclosure, and opens when Control is switched on; on a desktop, and
  for Master and the outputs, it starts open as before (PR #203).
- Fixed: on the Show screen the OSC address table cut off its Effect column in the 320 px side column (every row, at 1280
  and 1440 px wide); the addresses are a list now, address and arguments on one line and the effect under it (PR #205).
- Changed: an ingest job that is done or cancelled leaves the Media screen's queue a minute after it finished (a
  cancelled job from October was still listed on 2 November); a failed job stays with its error until it is removed
  (PR #208).
- Fixed: the status bar's outputs item said "on" whenever the compositor ran, also with no output in the project or an
  output without a display; it now counts the bound outputs: "2/3" in yellow when one is lost or has no display, "0"
  with none, "off" when the compositor is not running, and red under show lock in those three cases (a locked show
  without outputs is one); a phone shows the item only when it is yellow, red or off (PR #210).
- Fixed: the projector-wall wizard's and seam check's test patterns were saved on the outputs, one undo step per output
  and step that also cleared redo, and a second client's check could keep the first one's pattern as the outputs' own;
  they are now a lease (`output.pattern`) that is never saved or undone and ends when the wizard or check closes, its
  step moves to other outputs or the page is hidden, so "Give the test patterns back" is gone (B102, B103, PR #159).
- UI: an **Inputs** screen (key 3; Outputs, Patch, Show and System move to keys 4–7) lists the cameras, capture cards,
  displays and Syphon servers of folder 0 with their status, the layers that show them and, while one does, a
  camera's or display's size, rate and pixel format, with the frame counters in the selected input's panel. Forget, Forget all
  and the camera and screen permissions moved there from the Media and System screens; Media's folder 0 stays the
  picker. A permission's dot is yellow only while a layer shows an input that lacks it. The engine's permission
  texts name the Inputs screen (B137 step 1, DESIGN §12.1, PR #202).
- Fixed: two API uploads into a folder number the index had not seen yet (within about a second before the rescan, or
  any time with a library root that was missing at engine start behind a symlink, B140) created two folders, `003_red`
  and `003_blue`, and after the rescan the files of one of them were invalid ("duplicate folder number 3"); an upload
  now looks on disk for the folder with that number first, and creating a folder (`POST /api/library/folder`) with a
  number an upload already used answers 409 instead of making a second one (PR #144).
- UI: the Inputs screen lists the audio inputs with their channels and the default one. **Use for timecode** sets
  LTC on a device and channel in one undo step, and the selected input shows the timecode state and a level meter of the
  LTC channel, as Show's Timecode panel now does (`live.timecode.level`: the peak of the last tenth of a second in dBFS).
  The microphone permission LTC needs has a row with Authorize (`capture.authorize {kind: "microphone"}`), and a
  readiness item **Microphone permission granted** blocks show mode while timecode is set to LTC without it (also with the
  switch off). A grant in System Settings now reopens an LTC input that failed for it. `live.audio.inputs` replaces
  `live.osc.audioInputs` (B137 step 2, DESIGN §12.1, PR #207).
- Fixed: an LTC input stopped while macOS still asked for the microphone opened anyway once answered and drove the
  timecode clock with timecode off; a negative LTC channel crashed the audio thread; undoing a new project's first
  timecode change blanked the Show and Inputs screens (review of PR #207).
- Fixed: a library root that did not exist at engine start and whose path runs through a symlink (`/tmp`, a `~/Movies`
  linked to another disk that is mounted at start) was never rescanned after it was made: FSEvents resolves a watched
  path's symlinks only when it exists, so its events never matched. Uploads, folders made by hand and finished ingest
  jobs then stayed off the Media screen until **Rescan** or a restart. The index now watches the real path of the part
  that exists plus the rest (B140, PR #209).
- CI: a push or pull request that changes only `docs/` or Markdown files runs no jobs; no job reads them, except
  `docs/channel-map.md`, which `scripts/check-generated.sh` compares and which still runs CI (PR #212).
- Changed: ingest keeps the source's audio format. The library track is still interleaved LPCM (the player needs no
  compressed-audio decoder), but in the source's sample rate, channel count, channel layout and bit depth, integer or
  float, instead of everything resampled to 48 kHz stereo 16-bit; a compressed source (AAC, ...) decodes to 24-bit.
  The exceptions are what the reader accepts: 8–192 kHz, 8/16/24/32-bit (64-bit float becomes 32-bit), and more than
  two channels are still mixed to stereo because the player has no matrix mix yet (B143). Playback converts to 48 kHz
  stereo float as before (B19, PR #218).
- Changed: ingest keeps an anamorphic source's pixel aspect ratio (a 1440x1080 file meant as 16:9, for example): the
  ProRes or HAP track is tagged with it, the layer draws the movie at its display width in every fit mode, and the layer
  status and the Media screen show the display size. Before, such a file played squeezed with square pixels. Rotated
  footage is the exception: its display size is rendered with square pixels (B19, PR #220).
- Fixed: a variable-frame-rate source (a screen recording, some phone footage) came out of ingest with one output
  frame per source frame at the smallest frame duration, so a two-second recording could become a shorter file that ran
  ahead of its audio. Ingest now holds and drops by presentation time to a constant rate, the source's fastest rate up
  to 60 fps; a constant-rate source still comes out frame for frame (B19, PR #221).
- Fixed: `POST /api/ingest` for an image sequence with `fps` 0 took the engine down (a zero timescale in the writer),
  and the persisted job would have done so again at every start. The API now refuses a frame rate outside 1–240 with
  400, and `MovieWriter` throws on a non-positive rate instead of trapping (found in the review of PR #221, PR #222).
- Fixed: a rotated source with alpha (phone footage tagged with a quarter turn, ProRes 4444 or HEVC with alpha) came out
  of ingest opaque: the composition that baked the rotation in rendered over black. A quarter turn or flip is now applied
  to the pixels exactly (vImage, no resampling), alpha and the pixel aspect ratio come along (the ratio swapped by a
  quarter turn). Only an odd transform still goes through the composition (B18, PR #226).
- UI: an input's **Number** on the Inputs screen: a free number moves a camera, display or Syphon server there, a taken
  one swaps the two, within its kind's range (`capture.renumber`, `syphon.renumber`; programmer, undoable, refused in
  show mode, its undo and redo too). The catalog now moves running inputs when the project names each of them once on
  numbers of their own (two Syphon servers with one app and name stay where they are), so a swap of two running cameras
  and its undo hold, and a layer on the number an input left shows what is on that number now (B137 step 3, DESIGN
  §12.1, PR #211).
- Checked on hardware: display hot-plug (unplug, replug on the same and another port, a mode change under a bound
  output) rebinds within 25 ms of the display event, and show mode applies and restores a wanted mode (unplug/replug
  in show mode did not exercise the re-apply); no code change (B34, B56, DESIGN §9.6, PR #228).
- The "Supported hardware" readiness item is real: it asks VideoToolbox whether ProRes 422 decodes in hardware, so a base
  M1 (no ProRes engine) is expected to fail it hard and be refused show mode (from Apple's documentation; not run on
  one); the engine logs `proResEngine` at start (B144, DESIGN §5,
  PR #230).
- Fixed: a CI run with the VideoToolbox probe of B144 stalled fanousd at start on its macOS VM, main was red; the chip
  name decides now (only `Apple M1` lacks the ProRes engine) (B144, PR #232).
- Media screen: an anamorphic movie's label shows its shown size with the rate ("1920×1080p25"); the library index
  carries the pixel aspect ratio (`metadata.pixelAspect`, absent when 1); the index cache key gained a version, so every
  file is probed once more at the first start (B146, PR #231).

## 1.0.0-rc.1 — 2026-11-02 (Phase 8 from 2026-10-24)

- Renamed Lanthorn → **Fanous** (2026-10-25; name collisions, `docs/RELEASE.md` §7). Existing machine
  state moves once from `~/Library/Application Support/Lanthorn` and `~/Library/Logs/Lanthorn`.
- Fixed: the status bar wrapped to two rows and back as its frame time grew or shrank by a digit (8.9 ms → 126.6 ms)
  on a screen near 1440 px wide, moving the page below it by a row, also under a handle being dragged; the frame time
  now has room for its widest value, so with a fresh engine the bar fits one row from 1470 px and takes two at 1440
  (B134, PR #163).
- App icon and mark (a fanous lantern, `assets/`); UI fonts Atkinson Hyperlegible Next and Mono
  (Braille Institute, OFL), bundled with the UI, chosen for unambiguous glyphs when reading fast in the dark.
- Layer cap stays 32 for v1 (OPEN-8).
- Built-in content in folder 0: solid colour, the test patterns, a moving test card, colour sweep,
  clock and a frame-locked motion test (113), drawn on the GPU and selectable from the console or the UI.
  Layer status shows their size and "Built-in" instead of 0 × 0.
- Several canvases (up to 4): `canvas.add/remove`, a canvas per layer (`layer.set`) and per slice, one
  render pass per canvas, `canvas:<id>` previews; removing a canvas moves its layers and slices to
  canvas 1. Layers screen: a Canvas / This layer preview toggle (`layer:<n>` preview target). Show mode
  survives an engine crash, `kill -9` or Engine › Restart Engine: the engine resumes in show mode, keeps
  the display modes and shows a notice; a clean stop still leaves it. Outputs: Reset slice, Spread canvas
  (one picture across the slices of an object), Add slice fixed, only the selected slice has handles.
- Quitting the app asks whether to keep the engine running (default) or stop it too; logout and
  restart skip the question. Canvas size and frame rate are set on the Outputs screen and applied
  live (B31). Show mode applies each output's display mode and restores it afterwards (B33). UI
  values release only after masking a console for 10 minutes; Master and Output fixtures can be
  set from the Layers screen (B27).
- Project versions: `versions/` snapshots next to the project (start, show mode, every 10 minutes after a change, before a
  revert), named versions and Revert… on the System screen, undoable; OSC `/fanous/project/load` (B23, B35). A library root
  changed on the System screen takes effect at once, outside show mode and ingest (B51). Browser end-to-end tests with Playwright against a
  real engine, also in CI (B47). Syphon: the canvas arrives upright in other apps and Syphon inputs are sampled
  the right way up, effects included (B6). A scene may name a Syphon app without a server name
  (`"syphon": "App/"`): the first server of that app, for apps with a single server.
- Live layer thumbnails (B29): the Layers screen rows show each layer's own picture, 4 times a second, from one
  atlas pass on the GPU that runs only while someone watches (`sub {stream:"thumbs"}`); a layer that shows nothing
  keeps the library thumbnail. CITP consoles can stream single layers: `GVSr`/`VSrc` list the canvas and each layer
  as video sources (B41, scaling to a requested size still open).
- Layer channel 51 **Sync** (off / master group 1–8 / slave group 1–8) in the channel map, GDTF and OSC, and the
  `FSYN` clock packet codec; nothing sends or follows it yet (B60 step 2, DESIGN §23).
- Multi-server sync in the engine (B60 step 3): master layers send their clock on UDP 8002 (broadcast, or a unicast
  target in `settings.json` › `sync`), slave layers follow their group's master, freewheel and go lost after 2 s;
  `live.sync`, per-layer `sync` state, two readiness items and `sync` counters in `/metrics`. No UI yet.
- Multi-server sync in the UI (B60 step 4): `M3`/`S3` badges and the state in the layer detail, a "sync lost"
  status-bar item, System › Sync with the `sync.set` command for interface, port and target, and
  `docs/user/multi-server.md`.
- Per-universe settings on the Patch screen: protocol, interface, hold-on-loss and sACN priority (B28). sACN
  listens on all interfaces and shares its port with other sACN apps on the Mac; readiness warns about a
  missing or unusable interface and a failed sACN bind.
- Audio: forward loops are gapless (B3). Ingest makes rotated and flipped phone footage upright (B18).
  State sync and HTTP endpoints hide paths, host and TLS details from lower roles (B25). OSC burst
  regression tests; the reported loss is not reproducible (B30).
- Bonjour also advertises `_https._tcp` (TXT `path=/`) next to `_fanous._tcp`, so Bonjour browsers list
  the web UI with its port; `--no-network` advertises neither (B39).
- README rewritten around the console-as-controller story with screenshots and a tour GIF
  (`docs/images/`); the developer reference moved to `docs/DEVELOPMENT.md`; market research and
  positioning in `docs/marketing/positioning.md`.
- Test patterns reworked after a review: resolution-scaled lines, centred grid with border, aspect
  circle and diagonals, 100 % colour references, "Blend check" (was Blend zones), a readable output
  number, a 1 % black-level ramp.
- Fixed: opening the app showed no window when the engine was running (the engine registered as the app;
  it is now a helper app, `Contents/Helpers/FanousEngine.app`); service dialogs are sheets on the window;
  opening the app no longer restarts the engine in local builds.
- Fixed: periodic frame-drop bursts on a display output (two drawables blocked against the display's clock;
  now three, 0 missed in 6 min on the 120 Hz built-in panel).
- Review round (three review agents, then three fix branches):
  - Bugs: a projector could stay black after a display mode change; cue follow without a fade never fired;
    timecode triggers fired early across frame rates; malformed OSC numbers could crash the engine; output
    fixture numbers follow the output id; editing the cue list no longer shifts the current cue and removed
    cues release their values; dragging in the mapper is one undo step; warp sampled half a texel off;
    Output Freeze works; preview blend scaling.
  - Performance: no live updates without clients, DMX publishes only on change with O(1) lookups, no GPU
    work when nobody watches, static pictures and generators are not redrawn, decoders sleep on a full ring
    and pause after 2 s invisible, audio starts and stops with audio content, one preview stream per target
    (CITP always the canvas), timers only while used, HAP decodes in place, the UI pauses when hidden.
  - Usability: status chips next to the layer dots, Play on layer from the Media screen and a media picker
    in the layer panel, plain policy names, Show mode and lock in the status bar, a large GO with the next
    cue, bigger mapper handles with a nudge pad, handles that follow the warp, Undo toasts instead of
    confirmations, error messages with a next step, better contrast and 44 px targets, guidance after adding
    an output, physical values, empty states with an action, a shortcuts overlay.
- Fixed: mask and warp handles did not line up with the picture on outputs that are not 16:9 (the
  preview filled 16:9, the handles used the output's shape); the output preview now has the output's shape.
- Layers can be controlled from the UI (layer panel Control switch, `fixture.set`/`fixture.release`).
- Fixed: the first live document after a client joined could stall for seconds while the engine enumerated
  CoreMIDI and CoreAudio devices (over 5 s on the CI virtual machine: an empty status bar and no preview); the
  5 s refresh of those lookups also ran on the live feed. They now run off it, the first one at start, and a
  slow one is logged.
- Preview streams are sized to the browser (B32): 320, 640, 960 or 1280 pixels wide by the preview's width on
  screen, in the shape of what is shown; an output preview is no longer a 16:9 stream stretched into the output's
  shape. One encoder per target and size; past 4 encoders a new size of a target falls back to the nearest size it has.
- Fixed: the preview of a just added canvas was refused and stayed empty: it was asked for before the canvas
  rendered. A canvas preview now waits for the canvas switch, captioned "starting…", and one subscribed while the
  switch rebuilds the previews is no longer dropped as if its canvas were gone (B62 b).
- Fixed: after a refused preview request the next preview could stay on "connecting…": the refusal did not settle the
  waiting request, so the next reply went to the wrong one. A refused preview now names its stream (`error` with `id`
  and `stream`) and the UI shows "no preview" with the reason; a lost connection also settles waiting previews (B62 c).
- `npm run check` (svelte-check) type-checks the `.svelte` script blocks and applies Svelte's a11y rules, in
  CI's `web` job (B45). It found a type error in the preview's frame sizing (no behaviour change), a link
  announced as a status in the status bar (now a link inside a status element), a Preview prop read outside a
  reactive context, and two a11y warnings on the mapper SVG (ignored, with the reason in the source).
- Fixed: the preview of a just added (or undone) output was sometimes refused (about 1 in 30): clients got the
  project change before the engine's change handler ran. It now runs before any client hears of the change, so a
  client that asks for the preview of an output it was just told about finds it; the asynchronous parts (canvas
  switch, DMX patch, output windows) may still follow (B62).
- Fixed: a parallel `swift test` of the engine suite hung (every cooperative-pool thread waiting in `finishWriting`); the
  media-writing test helpers now run on a thread of their own and `scripts/test.sh` runs the tests in parallel again (B63).
- Fixed: a layer detail value changed just before picking another layer went to the newly picked layer (B80).
- Fixed: the GDTF's last channel set of Play mode, Control and other banded channels ran to 255 (a console showed
  "Scrub" for 144–255); the exporter now ends each with a set for the rest named after the band the engine decodes there (B72).

- Hardening: one engine per user (`engine.lock`), cumulative frame counters in
  `/metrics`, show mode hides the cursor over the outputs.
- `scripts/soak.sh` (scripted Art-Net via `fanous-bench dmx`, 1 s samples,
  `kill -9` restarts, pass/fail report) and `docs/RELEASE.md`.
- Bundle: hardened runtime with `scripts/entitlements.plist`, microphone and
  local-network usage strings, `NSBonjourServices`; `scripts/notarize.sh`
  (notarytool, stapler, dmg).
- Shell: Engine menu with a live status line, Start / Restart / Stop Engine
  (stop removes the LaunchAgent registration).
- User documentation in `docs/user/`.
- Fixed after Tim's first hands-on test: the app window answered every
  confirmation with "no" (removing an output did nothing) and ignored file
  pickers and downloads, because the web view had no UI delegate; test
  patterns were drawn flat over the output and ignored the warp, so aligning
  on a grid was impossible; the warp modes now say "Corner pin · 4 points" and
  "Mesh · up to 33 × 33"; ad-hoc rebuilds re-register the engine service (B54).
- 8 h soak on the M1 Pro passed (0 dropped frames, kill -9 → healthz 0.26 s,
  memory flat; `docs/benchmarks/soak-2026-10-24-0928.md`).
- Fixed: the engine renders without a scene file (the bundled agent did not);
  the project's source policy is applied (cues and OSC had no effect with the
  default `dmx`); sACN joins the patched universes, not 1–3; operators can
  switch timecode on and off (`timecode.enable`, also under show lock); the
  Patch screen has the source-policy selector.
- Fixed: an MTC source plugged in after the timecode source was set was only picked up after a settings
  change or an engine restart; MTC now reconnects when MIDI sources come and go. An unplugged MTC source
  is signal loss (Freewheel, then Lost after the freewheel time), leaves `live.timecode.device` at once,
  and `live.timecode.error` says "MTC source … is not connected" when none is left (B64).
- Syphon servers of other apps are layer content in folder 0, files 150–169, numbered in the order they
  appear and kept until the engine restarts (`live.syphon.servers`); the Media screen lists folder 0
  (generators and Syphon servers with their number and state) and the layer panel offers them. A layer on a
  server that went says "not running" (within about 11 s after a crash) and picks the picture up again when
  it returns (B61).
- The canvas preview's H.264 encoder is moved off the start path: on the CI virtual machine the engine sometimes
  never finished starting, its log ending at that step (B66). A preview's encoder is now made, for its first H.264 viewer, and released with
  the last; JPEG previews and CITP streaming need none. A browser that gets no H.264 description within 5 s falls back
  to JPEG (B66).
- The preview e2e tests wait up to 30 s on CI for the preview to stream (H.264 or JPEG) instead of 5 s (B81).
- Fixed: MTC timecode flickered between Locked and Freewheel while the sender ran; the lock window is now 1.5 times
  the source's update interval (MTC assembles a time every 2 frames, LTC decodes every frame) (B65).
- Fixed: CITP layer status and secondary displays read the parameter triple buffer beside the compositor, so the DMX
  writer could fill the slot the compositor was rendering from; they now read a copy the writer keeps (B71).
- Fixed: `roles.setPassword` and `sync.set` re-read `settings.json` and write only the role's password or the sync members
  given, so unknown fields, records that could not be read at start and hand edits to the other fields stay in the file; a
  file that does not parse is refused, not overwritten (B79).
- Fixed: a preview that was streaming stayed frozen ("no new frames") after a reconnect; it now lets go of its stream
  when the connection closes and subscribes again, once, when it is back (B68).
- Fixed: the 4 preview encoders bounded extra sizes only, so viewers on several targets could run more; the limit now holds
  across targets (a fallback size of the target or its canvas, else JPEG), and a released encoder goes to a viewer on a size or
  canvas fallback (a viewer refused to JPEG stays on JPEG in the browser, until B86) (B70). `/metrics` `preview.encoders` now counts H.264
  encoders: canvas 1 always, the others while they have an H.264 subscriber; JPEG-only streamers no longer count. It is a
  reservation count: for a few ms around an asynchronous release and create a fifth session can exist.
- Fixed: engine tests that slept a fixed time or waited a fixed budget failed in a parallel run on a loaded Mac; they now
  poll with a deadline or probe the listener first, so `scripts/test.sh` stays green under load (B67).
- Syphon numbers (folder 0, 150–169) are kept in the project (`syphon`), so they survive an engine restart; a server not
  seen since the start is listed greyed (`gone`), and `syphon.forget` (Media screen **Forget**) frees a number (B69).
- The §4.6 zero-malloc test counts only the compositor thread's allocations (a `malloc_logger` hook), not the process (B89).
- `fanous-bench` reports the compositor thread's allocations for each step (`compositorMallocs`, also per tick). It
  counts them with the tests' `malloc_logger` counter, not the process-wide `blocks_in_use` delta. The minimum with GPU
  work was 7 per tick (headless, one canvas, no output pass, no previews or thumbnails): 4 in Metal, 1 for
  `addCompletedHandler` and 2 for our completion closure; 4 since B105. The output pass, extra canvases, generators and previews add more (DESIGN §4.6, B97, B105).
- Fixed: removing a canvas ended the preview of a viewer that watched it only as a fallback (an output or layer at the
  encoder limit); it now keeps its own target when an encoder or another fallback is free, and an encoder the removal
  frees goes to a waiting viewer (B88).
- Fixed: the shell token test failed 1 run in 16, when the token ended in "0" (B84).
- Fixed: undoing `syphon.forget` overwrote a Syphon number another server had taken meanwhile; the undo is now refused (B90).
- Fixed: undoing a version restore (`project.revert`) could overwrite, rename or free a Syphon number another server had
  taken meanwhile; that undo (or redo) is now refused like the one of `syphon.forget`, and the history recorded against
  the replaced project goes with it (B91).
- Fixed: undoing `syphon.forget` (or a version restore) could put a Syphon server on a second number after it had taken
  another one meanwhile; that undo (or redo) is now refused (B92).
- Fixed: undoing a version restore that renamed only the app of a Syphon number could rename a server with the same app
  that had taken the number meanwhile; the history now holds whole entries and that undo is refused (B104).
- Fixed: the preview left its H.264 decoder open after every target change and disconnect; it now closes it (B85).
- Fixed: a new `settings.json` (hashed role passwords) and the shell token file were readable by other users between the write
  and the change to mode 0600; both are now written 0600 from the start, and a new Application Support folder is 0700 (B83).
- A change of mesh density keeps the warp: the new points are placed on the current surface instead of a flat grid
  (points shared by both grids keep their position); **Reset mesh** still flattens (M1, DESIGN §9.9).
- Fixed: a role password added to `settings.json` by hand while the engine runs was kept in the file at the next write but
  the role stayed open until a restart; every write now takes the passwords from the file as written (B82).
- Fixed: a preview refused H.264 at the encoder limit waited 5 s and re-subscribed as JPEG, so it was never upgraded; it now
  shows the refused stream's JPEG frames at once and turns H.264 when the engine frees an encoder for it (B86).
- Fixed: an output preview on the canvas stream at the encoder limit was stretched to the output's shape; it is now
  letterboxed and its caption says "canvas fallback" (B87).
- Projector walls in the engine (M1.1, DESIGN §9.9): `walls` in the project and `wall.add/set/seam/seams/remove`. A wall
  of 1×2 … 4×4 outputs computes each projector's part of the canvas (slice 1's source) and the overlap of the inner blend
  edges, and keeps one gamma and curve per seam for both sides; `fit: "makeCanvas"` sizes the canvas to the wall. A hand
  edit of a wall output's source or inner overlap becomes manual and stays; editing one side of a seam moves the other.
  `output.remove` refuses an output that is in a wall, and `canvas.remove` moves a wall on that canvas to canvas 1 with
  its slices. `BlendEdge.gammaRGB` is stored but not rendered yet. No UI yet.
- Mapping, iPad remote mode on Warp & Slices (M1.4, DESIGN §9.9): a **Remote** toggle (on by default on touch screens
  narrower than 900 px, remembered per browser) with the selection in large type ("r3 c5", "corner top-left"),
  previous / next point row-major, select row, column, edge or all (the group moves as one, in one `output.set`), the
  nudge pad at 1 / 10 px with a long press for 0.25 px, and a trackpad area (1 output px per 4 CSS px, ×4 above
  600 px/s). Moves go out at most ten times a second, taps in between added up; nudges of the same point or group
  less than a second apart are one undo step. Tab / Shift-Tab step through the points in the mapper, Esc lets go; the
  nudge pad's long press also works outside remote mode.
- Seam-check test patterns (M1.5, DESIGN §9.9): Grey 0 %, Grey 25 %, Grey 75 % and White, flat fields at that output
  signal level (Blend check is the 50 % grey), on test-pattern channel 4 of the Master and Output fixtures at 128, 144, 160
  and 176 (192–255 stays reserved), in the GDTF and the channel map, and as buttons on the Outputs tab. They follow the warp
  and blend map like the other patterns; they are not layer content in folder 0 (Solid colour covers a flat field).
- Fixed: the preview kept its "H.264" caption over a closed decoder while it fell back to JPEG; it now says "connecting…".
  The preview e2e tests read the mode from the start of the caption and accept the JPEG fallback a slow runner takes (B98).
- Fixed: test patterns ignored the output's Intensity %, the Output and Master Intensity and both Blackouts, so a console's
  Grand Master or DBO left a full-field pattern (White is 100 %) on the projectors. Patterns now follow the same Dimmer and
  Blackout as the picture, Raw included; bring the Dimmer up to focus. Freeze holds the picture, not the pattern.
- Removed: the hand-written SHA-1 in Core; the WebSocket accept key is CryptoKit's SHA-1 in the engine, next to the
  upgrade (repo audit 2026-10-29).
- Changed: the headless, drawable-loop and secondary-display drivers share one mach-clock `PacedThread`, and stopping one
  waits on a semaphore instead of polling the thread every 2 ms (repo audit 2026-10-29).
- Removed: dead web code from the repo audit 2026-10-29: `lib/health.ts` (`parseHealth`, `formatUptime`) with its test
  and `screens/Placeholder.svelte`, none of them imported; `/healthz` itself is unchanged.
- Changed: MIDI control and MTC input share one CoreMIDI source listener (client on the main thread, hot-plug,
  sources by unique id) instead of two copies (repo audit 2026-10-29).
- Changed: engine tests share one loopback `sendUDP` and one `tempDir` helper instead of hand-rolled copies (repo audit
  2026-10-29); no test or behaviour change.
- Mapping, projector-wall wizard and wall panel (M1.2, DESIGN §9.9): **New projector wall** on the Outputs tab (tap
  the projectors in order while each shows its Output ID, pick a grid that fits the count, overlap in % with a yellow
  hint below 10 and above 25, use a canvas or make one that fits with its size shown first; Cancel changes nothing).
  A panel per wall above the output list around a map of the wall: tap a seam for gamma (RGB linked or per colour),
  curve and Apply to all seams, a projector for its black floor, Geometry for the overlap, Edit layout… and Remove
  wall. Seam check steps Grid, Blend check, Grey 0/25/75 % and White over every projector of the wall with what to
  look for and which control to turn, and gives each output its own test pattern back. Wall badges in the output
  list, "manual" chips with Back to wall on the blend edges and slice 1's source. Leaving the Outputs screen ends the
  check and the wizard; an output keeps its own pattern on record (also across a reload, with **Give the test patterns
  back**) until the engine has taken it back. `docs/user/outputs-and-mapping.md` › Projector walls.
- Removed: the CITP/MSEX codec's unused direction (repo audit 2026-10-29): Fanous only serves, so Core no longer
  decodes server messages (`PLoc`, `SInf`, `LSta`, ...) or encodes client ones (`PNam`, `CInf`, `GELI`, ...); a
  console that sends a server message is still ignored, not Nacked. Tests pin the server's bytes.
- Removed: `LTCFrame.userBits` (repo audit 2026-10-29): the LTC decoder unpacked the user bits of every frame and
  nothing read them.
- Removed: `fanous-bench spike` (the Phase 2 decode spike; `fanous-bench run` reports decode timing) with the engine's spike-only
  switches, and the unused `run --ring` and `dmx --hz/--host/--seed` flags (repo audit 2026-10-29).
- Removed: `fanous-bench syphon`, the Phase 3 Syphon acceptance probe; `SyphonTests` cover SyphonOutput → SyphonInput
  (repo audit 2026-10-29).
- Fixed: a thumbnail or DMX `sub` reply could reach the client before the engine had subscribed it (thumbnails) or
  reported the DMX monitor active (DMX), so a test that checked the subscription right after the reply failed under load
  (B94).
- Fixed: a role password in `settings.json` hand-edited to 0, negative or more than 10 000 000 PBKDF2 `iterations` crashed
  the engine at the next login of that role, or stalled it; such a record now makes `passwords` unreadable: logged, a
  running engine keeps the passwords it has, and the next start leaves every role open until it is fixed (B93).
- Added: `/metrics` `preview.jpegOut`, `preview.jpegFailed` and `preview.jpegDropped`: JPEG preview frames made, encodes
  that returned nil (logged once per streamer as "preview JPEG encode failed") and JPEG sends a connection refused; the
  B86 e2e puts all three into its CI warning when a viewer refused to JPEG gets no frame, so the next occurrence names
  the encoder, the send queue or the network (B99).
- Fixed: a preview refused H.264 at the encoder limit froze on its last JPEG frame ("H.264 encoders busy") when the engine
  moved it to a new stream whose encoder was slow or failed. A refused preview now re-subscribes as JPEG after 5 s without
  a frame and stays on JPEG until it subscribes again; a healthy H.264 preview is never demoted after its decoder is
  configured (B95).
- Fixed: a layer or output preview on its canvas's stream at the H.264 encoder limit, in the same aspect as its box, showed
  the whole canvas as if it were the target. The engine now says `fallback: true` in the preview `sub` reply and `stream`
  descriptions, and the caption says "canvas fallback" whatever the shape (B96).
- Fixed: the Master intensity dimmed a mapped output twice (into the canvas and again in the output pass), so a Grand
  Master at 50 % gave 25 % on the projectors and 25 % gave 6 %. Outputs now take it once, as the canvas preview, Syphon and
  CITP do, so they are brighter than before at Grand Master levels between 0 and 100 %; 0 %, 100 % and Master Blackout are
  unchanged. A frozen output follows later Grand Master moves from the level it froze at; Freeze engaged at Master 0
  holds the first picture drawn above 0. The black lift of a blend is the projector's black floor: on the picture it now
  stays put while the Grand Master moves (it used to go down with it) and is 0 at Master 0 and at either Blackout (B100).
- Fixed: a Syphon message arriving while a Syphon input disconnected or an output stopped could crash the engine. The
  callback used the vendored Syphon message receiver after it had been freed. The message port now keeps the receiver
  alive until the callback returns (B106).
- The compositor no longer registers a completion handler per tick: later ticks poll the committed command buffers and
  book GPU time, late flags, `completed` and GPU errors, so the minimum with GPU work drops from 7 to 4 allocations per
  tick (the 4 inside Metal). GPU numbers in `/metrics` arrive a few frames later (B105).
- Fixed: the Outputs screen preview of a frozen output (Output Control = Freeze) kept moving while the projector held.
  It now holds too, at the Grand Master level the output shows, and goes live again when Freeze is released. An output on
  a secondary display or on no display holds from the preview's own next frame, which can be a few frames later (B107).
- Fixed: below a Grand Master of 100 % a lower layer showed through an opaque layer above it (green over red at 50 % gave
  (63,128,0) instead of (0,128,0)), on the canvas preview, Syphon, CITP and every output. The Master now dims each layer's
  colour instead of making it transparent, so the picture dims as it looks at 100 %, in every blend mode (B108).
- Syphon publishing allocates 4 times per frame on the compositor thread instead of 8: the vendored Syphon server's flip
  draw makes its render pass descriptor once instead of every frame (B109).
- A built-in generator that redraws allocates 2 times per tick on the compositor thread instead of 8 (test card) or 9
  (the clock, once a second): it makes its render pass descriptor and label once, and the time digits no longer go
  through an array (B112).
- Added: per-output colour, gain R, G, B and a black offset, set by eye on the Outputs tab and on a projector wall's
  projector tile, where the seam check's Grey 25 %, 75 % and White steps now point (M1.7). The black lift and the black
  offset add light in linear terms: Grey 0 % looks as before, but the area outside the overlaps no longer brightens at
  mid greys (a lift of 8 % raised 25 % grey by 20 code values, now by 2).
- Added: per-colour blend gamma (M1.6, OPEN-14). With Link R, G, B off, a projector wall's seam shows Gamma R, G and B in
  place of its single gamma, and each now changes its own colour in the overlap, for a colour shift only inside a seam;
  the "(in effect)" label is gone. The wall map labels such a seam RGB, and on the Outputs tab its edges show the three
  values with **One gamma for R, G, B** in place of the Gamma field. The blend map is `rgba16Float`: 8 bytes per pixel, ≈ 66 MB for a 3840×2160 output with
  a blend (was 33 MB). Without per-colour gamma the picture is unchanged.
- Each compositor tick reads its output set once and draws its Freeze holds, the output preview and the output pass with
  it, so an output change or display rebind that lands during a tick takes effect on the next one. The tick now holds a
  frozen output before the preview tap; the picture is unchanged (B110).
- Fixed: stopping a render service could stop its Syphon canvas server while a compositor tick was still publishing to
  it (a display-link tick longer than 50 ms, or a thread that did not stop within 1 s), or while the GPU completion of
  an earlier publish was still notifying its clients. Every driver's stop now waits for its last tick, the render queue's
  completions are waited for after that, and only then is the server stopped; a thread or completion that does not finish
  within 1 s is logged and the server is left to the process (B113).
- Fixed: editing an output while it was frozen (Output Control = Freeze) made it, and its preview, hold a later frame.
  A frozen output now keeps the frame it held across an edit (B111).
- Changed: the black lift follows the coverage on an output blended on both axes, such as a wall with rows and columns
  (M2.1, F3). Every point now rises to the black level of the corner where four projectors overlap, which used to stay
  lighter than the seams: the lift reads its value in a two-projector seam and 3^(1/2.2) times it where one projector lights alone.
  Check Grey 0 % again on such a wall. Outputs blended on one axis are unchanged.
- An output edit recompiles only what it changed (M2.2, DESIGN §9.10 item 0): blend maps, warp fields and mask rasters
  are cached by their settings and size, so a slider drag on one output no longer rebuilds every other output's blend map
  each time, and the output previews keep theirs too. On a 2×2 wall of 1920×1080 outputs, an overlap edit compiles in
  13 ms instead of 51. The picture is unchanged.
- Design: cameras, capture cards and screens as folder 0 files 1–32 (DESIGN §8.2.1, B73): capture cards first-class
  (UVC and driver-backed in-tree, SDK-only cards in-tree or as plugins after a licence check), AVFoundation
  `2vuy`/`yuvs`/`420v`/`BGRA` and ScreenCaptureKit `BGRA` as `LiveTextureSource`s, one catalog with Syphon, camera and
  screen permissions with a readiness item (R18).
- Live inputs hand the compositor one `LiveFrame` (B73 step 1a, DESIGN §8.2.1): up to two planes, a pixel kind and the
  row order, read once per tick so the planes of two different frames are never mixed. An 8-bit packed 4:2:2 frame
  (`2vuy`, a half-width `rgba8Unorm` texture) and an 8-bit bi-planar one (`420v`, `r8Unorm` + `rg8Unorm`) read through
  the existing video-range shader paths, the packed one at its full width. Groundwork for cameras and capture cards;
  Syphon and the generators are unchanged.
- Changed: the Syphon numbering (folder 0, 150–169) is one `LiveCatalog` that the coming capture inputs share (B73 step
  1b, DESIGN §8.2.1): a kind per range (capture devices 1–20 in `capture`, displays 21–28 in `screens`, windows 29–32 in
  `windows`), and the undo/redo checks of `syphon` cover those keys too. Syphon behaves as before; nothing is captured yet.
- Added: the **Keystone** DMX mode (M2.3, DESIGN §6.4a, §9.10 item 2), a fourth fixture mode of 16 channels patched per
  output next to its Output fixture: the four corners' X and Y, 16-bit, ±50 % of the output, centred is no change. It
  moves the whole mapping, slices, masks and test patterns, on top of the hand alignment; the blend map stays put and Raw
  bypasses it. Corners that would fold the picture are refused and the last working keystone stays. The output row and
  Warp & Slices show "Keystone active" or, in yellow, "Keystone invalid"; the preview shows the mapping as edited. In the
  channel map, GDTF (a fourth mode), OSC (`/fanous/keystone/{n}/{key}`) and on the Patch screen; the other three modes
  are unchanged.
- Fixed: a fixture patched after the project's source policy was set (Console + UI or Internal) stayed on Console
  only until the policy itself changed, so its UI, cue, OSC and MIDI values were ignored. A newly patched fixture now
  takes the project's policy, and a policy change reaches the output at once instead of at the next DMX change.
- An Output fixture follows its output: `output.add` patches it next to the Master (Master address + 8 per output, the
  standard addresses 9, 17, 25, 33 …) when that range is free, `output.remove` unpatches it in the same undo step, and a
  new project no longer starts with Output 1–4 patched. `patch.set` refuses an Output fixture without its output, and
  opening a project unpatches such fixtures, so the Patch and Layers screens show exactly the outputs that exist. The
  Patch screen lists every output's fixture (also unpatched ones, so Output 5 and up can be patched), has **Add
  output**, and for a selected output says which display shows it, links to Outputs & Mapping and has **Remove output**.
  A Keystone fixture follows the same rule (patched by hand, unpatched with its output). Console control covers outputs
  1–8, so output 9 and up gets no Output fixture. Fixed on the way: an output whose fixture was unpatched kept its last
  console values (a Blackout stayed black).
- The Media screen lists cameras and capture cards as folder 0 files 1–20 (B73 step 2c, DESIGN §8.2.1): a group
  "Cameras and capture cards (1–20)" before the Syphon servers with the same green dot, "not running", "not seen since
  the engine started" and "in use by another app", **Forget** and **Forget all not running**, a line when the camera
  permission is not granted, and "Displays (21–28)" once displays are numbered. The layer panel's folder 0 picker lists
  them too ("Built-in content and live inputs"), and folder 0 is now "0 · Built-in and live inputs". The System screen
  shows the camera and screen permissions with **Authorize**. An engine without capture shows none of it.
- Fixed: a layer unpatched while it played (Unpatch, address 0, Remove last layer or a lower layer count) kept playing at
  its last values, and nothing could stop it: the UI, OSC, MIDI and cues reach only patched fixtures. An unpatched layer
  now goes to its defaults (intensity 0, no file: black), and an unpatched Master to 100 %, Normal, speed 100 % and no
  test pattern instead of holding the show at its last level. Hold on loss is unchanged: it is for a patched universe
  that goes silent.
- Added: cameras and capture cards as live layer sources (B73 step 2a, PR #116, DESIGN §8.2.1). A scene `media` entry
  `{folder: 0, file, capture: "<device uid>"}` shows an AVFoundation capture device (a webcam, a UVC or driver-backed
  capture card, an iPhone over Continuity Camera) at its input's size and the canvas rate (59.94 and 60 count as one;
  the fastest rate below when it cannot reach it). `2vuy`, `yuvs` (new pixel kind `.yuy2`) and `420v` stay 4:2:2 or
  4:2:0 on the GPU, other formats come as BGRA. The layer reads "no signal" after 2 s without frames and keeps the last
  picture. Frames, drops, pool shortages (`outOfBuffers`) and unusable frames are counted per layer and logged every
  minute. The camera permission is asked only outside show mode. The app and the engine carry the camera entitlement
  and usage text. Numbered files 1–20 follow with the capture catalog.
- Added: capture devices are folder 0 files 1–20 (B73 step 2b, PR #120, DESIGN §8.2.1). The engine numbers every
  camera, capture card and Continuity Camera it sees (lowest free number), keeps the numbers in the project (`/capture`
  `{"1": {uid, name, model}}`, added to older projects on open) and gives a device its number back after a restart or a
  replug; a UVC device on another USB port keeps its number when its model and name match exactly one device that is
  not running. A console or the UI selects File 1–20 in folder 0 like a generator. Two layers on one device share one
  capture session. A device that goes reads "not running" and keeps its last picture, and its return reconnects the
  layer; a device another app has open reads "in use by another app". `live.capture` lists the devices and the camera
  permission. New commands: `capture.forget {file?}` (frees numbers of devices that are not running, undoable) and
  `capture.authorize {kind: "camera"}` (asks for the camera permission, not in show mode; `screen` comes with displays).
  New readiness item "Capture permissions granted": it fails while a device is numbered and the camera is not granted.
- Design: what a patch means, and a clearer Patch screen (DESIGN §6.6, B120). A fixture exists without a patch, and
  the patch is only its console address. The screen groups fixtures by kind (layers, the Master, outputs with their
  Keystone) and patches a group as a block, with the groups taken from the channel map, so a new mode of an existing
  kind needs no UI code. Universes and the source policy get their own blocks, and a Patch sheet says what to patch on
  the console.
- Added: `/api/channel-map.json` lists the fixture modes under `fixtures`, in display order, each with its `mode`, `name`,
  what it is patched per (`per`: `layer`, `machine` for the Master, `output`) and whether it is `optional` (Keystone)
  (DESIGN §6.6 item 3, ADR-0008 amendment). `footprints`, `modes`, the GDTF file and `docs/channel-map.md` are
  unchanged; the Patch screen does not use it yet.
- Changed: the Patch screen has a **Universes** panel and a **Who controls** card (DESIGN §6.6 item 4, step 4). The
  panel lists every universe that is patched, heard now or has settings, with its protocol, interface, Hold on loss,
  health pill and the fixtures on it ("Layers 1–8, Master"), or "heard, nothing patched", "feeds A 0.0.0" (the pair of
  a patched universe) or "not used"; a universe without fixtures shows a loss as yellow "quiet", and the open or
  monitored universe keeps its row while its console pauses. Tapping a row opens the universe's settings, which moved
  there from Selected fixture, and shows it in the DMX monitor. The toolbar's Source policy is now the Who controls card
  with a line explaining the choice; its options are named Console only, Fanous only (UI, cues, OSC, MIDI), Console and
  Fanous (latest change wins / highest value wins), the Layers screen's Source badge says Console, Fanous, Both · latest
  or Both · highest, and the Show screen's warning points to Patch › Who controls. The stored values (`dmx`,
  `internal`, `ltp`, `htp`) are unchanged.
- A fixture exists without a patch (B120 step 1, PR #122, DESIGN §6.6 item 1): every layer up to the layer count (at most
  32), the Master and each output's Output and Keystone fixture can be controlled whether it has a console address or
  not; the patch is only the console address. An unpatched fixture follows the source policy: at its defaults under
  Console only, controlled by the UI, cues, OSC and MIDI under the other policies, so a show without a console no
  longer has to patch its layers. Before, the UI, cues, OSC and MIDI reached only patched fixtures. Unpatching a
  fixture, or moving it to another universe, drops the console's values and keeps the UI, cue, OSC and MIDI values.
  Under Console + UI the console takes part only once its DMX was received: a fixture whose console was never heard,
  patched or not, can be set below its default from the UI or a cue with highest wins. Before, the default (Master
  full) won; now a blackout cue before the desk is on blacks out. A new or moved patch entry on a universe that is
  being received takes its values at once. A layer added while a cue holds values takes them at once.
  `live.dmx.fixtures` and OSC feedback list unpatched fixtures too.
- Added: `patch.setMany {entries: [{fixture, universe, address}]}` and block slots (B120 step 2, PR #124, DESIGN §6.6 item 2).
  `patch.setMany` patches or unpatches several fixtures in one command and one undo step; each entry is checked as
  `patch.set` checks it, and one bad entry or a fixture listed twice refuses all. `patch.set` and `patch.setMany` refuse
  an address for a layer that does not exist (above the layer count, or above 32); before, `patch.set` accepted it and
  the entry did nothing. Address 0 still removes any entry. A new layer (Add layer, `layers.setCount`) goes on its slot
  of the Layers block: with Layers 1–8 moved to A 0.0.4 from 1, Layer 9 lands on A 0.0.5 at 1. When the layers are not
  one block it goes right after the layer before it, else at its standard address, and it stays unpatched when that
  range is taken. Before, it took its standard address when that range was free. Layers above 32 get no address. The
  slot rule (`Patch.slot`, `Patch.blockStart`) has shared test vectors in `Tests/Fixtures/patch-slots.json`.
- Added: whole displays are folder 0 files 21–28 (B73 step 3a, PR #127, DESIGN §8.2.1), engine side. The engine numbers
  every connected display that no output is bound to, keeps the numbers in the project (`/screens` `{"21": {uuid,
  name}}`, added to older projects on open) and captures a selected one with ScreenCaptureKit: BGRA in sRGB at the
  display's pixel size fitted into the canvas, at the canvas rate, without the cursor and without the engine's own
  windows. Two layers on one display share one stream. A display that goes, or that an output is bound to, reads "not
  running" and keeps its last picture; a scene entry `{folder: 0, file, screen: uuid}` also works. `live.capture.screens`
  lists the displays. `capture.authorize {kind: "screen"}` now asks for screen recording (before: refused with
  `unavailable`): the engine waits up to two minutes for the grant (`permissions.screen` "pending") and then restarts
  itself, since macOS applies the grant to a new process only. Without the grant a display layer reads "screen
  permission not granted: authorize on the System screen, then Engine › Restart". `capture.forget {file}` also frees
  21–28. The readiness item "Capture permissions granted" fails while a display is numbered without the grant, and
  warns while one is numbered with it (macOS asks again about monthly).
- The web UI and user guide for displays as folder 0 files 21–28 (B73 step 3b, PR #126, DESIGN §8.2.1): the Media
  screen's "Displays (21–28)" group says that a display used as an output reads not running and that macOS asks again
  about once a month, shows a line while the Screen permission is not granted or waiting, and offers **Forget** for a
  display that is not running; the cameras' **Forget all not running** is now "(cameras and displays)", since it frees
  both. The layer panel's folder 0 picker groups its items under the Media screen's headings. On the System screen the
  Screen row reads "waiting" with **Authorize screen** disabled for about two minutes while the engine waits for the
  grant, and "opens System Settings; a grant restarts the engine" while denied; the Authorize buttons now name their
  permission. The user guide covers displays, the grant and restart, the monthly re-confirmation and the readiness
  item, and a troubleshooting entry for a black display layer.
- Added: **mapping presets** (M2.4, DESIGN §6.4, §9.10 item 3). An output stores its warp and slices, masks included,
  under a number 1–255 (`output.preset.store`, `recall`, `rename`, `remove`; one undo step each, also for a whole wall);
  blend, black floor, colour, intensity and region stay live. Output channel 6, **Mapping preset**, shows preset N while
  it holds N and the edited mapping at 0, as a cut (M2.5 adds the fade); a number the output lacks keeps the edited mapping. **Hold to
  compare** shows a preset from the UI over channel 6 (a 5 s lease, `output.show`, renewed while held). The keystone
  moves the preset too, Freeze holds across a preset change, and the preview and the editor keep the edited mapping. A
  Presets strip on Warp & Slices and on the wall panel; "Preset N (console)", "Preset N (compare)" and "Preset N missing"
  on the output row and under the preview. Output ch 6 is in the channel map, GDTF and OSC (`/fanous/output/{n}/preset`);
  the footprint stays 8. Projects without presets save as before.
- Changed: a universe's **Hold on loss** setting is now called **Hold on signal loss**, and **Loss after (s)** is
  **Signal lost after (s)**, in the Universes panel and the user guide (PR #125). The stored fields (`holdOnLoss`, `lossTimeout`)
  and their options are unchanged.
- Fixed: a layer added at runtime (Add layer, `layers.setCount`) stayed empty until the engine restarted (B121, PR #128).
  The renderer now holds all 32 layers the parameter snapshot addresses from start; an empty layer makes no draw item
  and costs about 1 µs per tick. `live.layers`, readiness and CITP list the project's layers, not the 32. A removed
  layer has no fixture, so its parameters fall back to no media and it lets its media go (as before).
  `fanous-bench` gives each step's layers their parameters and empties the rest, and its `--dissolve` toggle writes every
  layer's parameters: it wrote only the file number into a triple-buffer slot that holds an older write, not the last.
- Added: the **mapping preset morph** (M2.5, PR #129, DESIGN §6.4, §9.10 item 3). Output channel 7, **Mapping fade** (0 = cut,
  1–255 = 0.1–25.5 s, as Layer Dissolve), glides an output from one preset to the next when channel 6 changes: warp,
  slice corners, source rectangles and opacity move in one pass, slices paired by id; a slice on one side only (or on
  another canvas) and the masks switch at the start. A change during a glide jumps to where that glide was going and
  glides on from there; Compare, Recall and a fade of 0 cut; on DMX loss the morph follows channel 6. Channel 7 is read
  when channel 6 changes, as Dissolve is when the media changes. The keystone applies on top, Freeze holds across it,
  and the preview keeps the edited mapping. `live.outputs` gets `morph: { from, to, fade }` as drawn while one runs,
  and the badge reads "Preset A → B", "Edited → Preset B" or "Preset A → edited". Channel 7 is in the channel map, GDTF
  and OSC (`/fanous/output/{n}/fade`); channel 8 stays reserved.
- Fixed: the engine could hang on quit, Restart Engine or SIGTERM in `citp.stop()`, waiting on a CITP PLoc beacon stuck in
  a blocking `sendto` (B123, PR #134). The CITP beacon and sync sender sockets are now non-blocking: a datagram the kernel
  cannot take at once is dropped and counted (`live.citp.beaconsDropped`, `packetsDropped` in `live.sync` and `/metrics`),
  logged at most once a minute. Packet contents and timing are unchanged.
- Changed: the readiness item **Capture permissions granted** is split into **Camera permission granted** (`camera`) and
  **Screen recording granted** (`screen`), each acknowledged on its own, and both look only at inputs in use: a layer
  showing folder 0 file 1–20 or 21–28, or a scene entry with `capture:` or `screen:` (B122, PR #133). The built-in
  camera and the main display no longer fail or warn on every machine just by having a number. Not granted still fails
  until acknowledged; a display in use with the grant still warns (the monthly re-ask); the camera never warns.
- Changed: **Authorize screen** asks macOS once and opens System Settings; allow Fanous Engine there, then choose
  Engine › **Restart Engine** (B125, PR #132). macOS applies the grant only to a new engine process, so the two-minute wait,
  the "waiting" row and the engine's self-restart are gone; `live.capture.permissions.screen` reads `granted` or `denied`.
- Changed: the Patch screen groups its fixtures and patches a group as a block (B120 step 5, PR #135, DESIGN §6.6
  items 2–4). The fixture table and Selected fixture are gone. **Layers** (the count with − and +), **Master** and
  **Outputs** (one row per output with its Output and Keystone fixture, its display and a link to Outputs & Mapping,
  and Add output) come from the channel map's `fixtures`, so a new mode of an existing kind appears without UI code;
  32 layers are one line of chips; a chip on another universe than its block's start names it ("A 0.0.1 · 1"), and a
  chip off the block says OFF. Each group reads its block from where its fixtures are: "Block · A 0.0.0 from 1"
  with the start universe and address as fields that move the whole group (Keystones with their outputs) in one step,
  "1 unplaced", "Custom · 2 of 8 off the block" with Re-lay as block, or Patch as block at the standard position. A
  Keystone's Patch puts it on its slot after the outputs, or on the first free 16 channels after it. A new layer whose
  slot the Master holds says so on the block line ("Layer 9: no address · A 0.0.1 1–64 is taken by Master") and the
  Layers group offers Move Master and outputs after the layers. Every multi-fixture change is one `patch.setMany`, one
  undo step, with a toast; a block that would run past the last universe is refused with the reason and nothing sent.
  Tapping a chip opens its editor in the group, with the focus (universe, address, Patch at its slot or Unpatch,
  Remove output); its fields, the block fields and buttons and the layer count are locked for other roles and under
  the show lock, the chips stay readable. Layers above 32 get a caption. The status words follow
  Who controls: "no address · stays dark" for a layer under Console only, "no address · at defaults" for the Master
  or an output, "no address · Fanous only" under the other policies, and "not used" for a Keystone; "unpatched" is
  gone from the screen, the Layers screen says "no address" and the DMX monitor calls an empty channel "free". The
  slot rule's shared vectors (`Tests/Fixtures/patch-slots.json`) now run in the web tests too.
- Added: the **on-output edit overlay** (M2.6, PR #136, DESIGN §9.10 item 4, F4). While Warp & Slices is open, the
  output draws the mapping being edited on the projector: the corner pin's edges or the mesh's grid lines, every slice's
  outline and its mask's, through the warp and the keystone, 2 px white with a 1 px black edge, and the selected point
  as a yellow crosshair with a digits-only label ("3·5" for a mesh point). It follows Blackout and the Master, and is
  not drawn on previews, in Raw, or while a preset shows or a morph runs ("Overlay hidden: …" says why). A **Show on
  output** switch, on when the tab opens; the UI renews the lease (`output.overlay {id, on, selected?}`, 5 s, never
  saved or undone) every 2 s and stops after 10 minutes without an edit; show mode and show lock end it. `live.outputs`
  gets `overlay` (`shown`, `preset`, `raw` or null).
- Added: the **Patch sheet** on the Patch screen (B120 step 6, DESIGN §6.6 item 4), what to patch on the console,
  for every role: a line per block and universe (per fixture in a Custom group) with the GDTF's fixture type and
  mode ("Fanous", "Layer (64ch)", with its footprint), count, universe ("A 0.0.1 = universe 1", or 2 with **Count
  Art-Net universes from 1**, remembered in the browser; the pair for a universe set to receive the other protocol)
  and every address, and a red line when fixtures collide. **Print** prints the sheet alone; **Copy** gives
  tab-separated text for a spreadsheet (PR #137).
- Changed: the capture permission texts say "allow Fanous" (the System Settings entry; macOS books the engine's
  grants on the Fanous app, the prompts still name "Fanous Engine"); DEVELOPMENT.md explains the stale entry after
  an ad-hoc rebuild, the `tccutil reset` recipe and why to choose Later in the "until it is quit" dialog (B127,
  PR #138).
- Fixed: universe pills wider than the status bar (a phone from 3 universes, an iPad from about 6) widened the page
  sideways (136 px with 3 at 375 px); the pills now wrap onto a second row (PR #140).
- Fixed: the global keys (1–6, L, Cmd/Ctrl+Z, Space on the Show screen) acted on the page under an open dialog: after
  Copy in the Patch sheet, 1 left the screen and L toggled the show lock. They now do nothing while a modal dialog is
  open; ? still closes the shortcut list (PR #139).
- Changed: **masks v2, the engine step** (M2.7, PR #141, DESIGN §9.10 item 5, F5). A slice has `masks` instead of
  `mask`: any number of add and subtract masks, each a path whose points may carry Bézier handles (offsets from the
  point) or a greyscale image from the library (luminance is visibility, stretched over the output); the slice shows the
  union of its add masks (all of it without one) minus the union of its subtract masks, filled with the nonzero rule.
  Projects and stored presets from before load with their mask as one add mask (also on a version revert; a negative
  feather becomes none); a page opened before the update is refused when it sends `mask` ("reload the page"), also
  when it adds a slice. An old mask that crosses itself now fills by the nonzero rule (it was even-odd, which punched
  the middle out of a star drawn in one stroke); otherwise existing masks render as before. A new banded rasteriser
  feathers only near the filled region's edge (a path's segments running through its own fill make no ramp), on a
  grid as coarse as before for wider feathers: 2,000 segments at 3840 × 2160 take about 1–2 ms at any feather. A
  missing image mask, or one that names a movie, covers nothing and the new readiness warning "Image masks found"
  names it; a saved-over file is rasterised again once, and stays in use while the library probes it. The edit
  overlay draws every mask's outline, curves included. Warp & Slices shows every mask's points and outlines and its
  tools act on the selected point's mask, else the first path mask; making several masks, curves and image masks in
  the UI comes with M2.8.
- Fixed: a display changing role (master ↔ secondary, or every display on a canvas change) while its old render thread had not stopped within 1 s handed
  the old Freeze holds to the new thread, which could read them under the old thread's write; the new set now holds
  afresh in that case, with a warning (B118, PR #147).
- Fixed: two uploads into one folder in quick succession both got file number 001 and the second ingest job failed
  ("destination already exists"); the number now skips jobs still in the queue and files on disk the index has not
  seen yet (PR #143).
- Added: **masks v2, the tools** (M2.8, PR #148, DESIGN §9.10 item 5, F5), the last step of M2. Mask mode of Warp &
  Slices has the tools **Polygon** (tap the corners), **Rectangle** and **Ellipse** (drag a box; **10 % inside**
  without a drag), **Freehand** (drag along the outline, with a finger on an iPad: simplified to 2 output px, sharp
  turns kept as corners, smooth elsewhere) and **Image mask** (a still from the library); each adds an add mask as one
  undo step. A **mask list** per slice: Add or Subtract, **Invert**, feather (path masks), **Redraw**, **Remove**.
  Subtract masks show dashed with hollow points. The selected point shows its Bézier handles, which drag (also past
  the output's edge) and Backspace removes; a double-tap (or **Smooth point**) makes a point smooth or a corner again;
  Add points on a curve splits it without changing the shape; Tab and the iPad remote step through the handles too
  ("mask point 5 in"). Slices mode: **Triangle** (the top corners meet mid-edge) and **Circle** (an ellipse mask
  filling the slice). A tap on a handle without moving it no longer writes the point; Redraw no longer overwrites
  another mask when another client changed the list meanwhile.
- Changed: a camera (built-in, iPhone over Continuity Camera) opens at the largest size that fits canvas 1 and holds
  the canvas rate, else the largest that fits, instead of its active format's size (the iPhone stayed at 640x480);
  capture cards and UVC devices keep following their input (B126, PR #149).
- Changed: the live document's audio input list is read from CoreAudio when CoreAudio reports a device coming or
  going, not every 5 s; the sporadic 0.5–2 s `host lookups slow` warnings came from that poll (B133, PR #153).
- Fixed: the −/range/+ sliders of an output's colour and of a wall's seams, black floor and overlap jumped back to an
  older value on release until the engine's echo arrived, lost quick −/+ taps, pulled each other back when two were
  dragged at once, and could stop following Undo and other clients after a drag that ended where it started; a wall's
  gamma R, G, B and its two overlap axes could undo each other when set within a round trip. One shared slider now
  shows what it sent until the engine's value changes to it (at most 1 s) and steps −/+ from there (B114, PR #156).
- Changed: the status bar fits one row from 1440 px wide (a fresh engine's took two up to 1775 px): timecode shows
  only while it is switched on and ingest only while a job runs (DESIGN §12), and the items are a little narrower.
  With timecode on it takes two rows below about 1550 px until DMX arrives, as silent universe pills are wider
  (PR #152).
- Fixed: on a phone the "Show mode resumed after the engine restarted" note in the status bar spilled 19 px over
  the row below (fps, dropped); a status bar item that wraps now grows (PR #154).
- Fixed: ProRes frames (ProRes 422 as 16-bit planes, ProRes 4444 as `y416`) read about 1 code low at white and with
  a slight green cast in neutral chroma: the layer shader used 8-bit video-range ratios for every depth. 16-bit
  planes now use the same levels at 16-bit scale (B119, PR #160).
- Fixed: the output pass's "mapped output" encoder label, and the preview and thumbnail encoders' labels, allocated once per
  assignment on the compositor thread (a 13–15-byte Swift `String` bridged to a fresh `NSString`); they are made once
  now. The canvas, "output" and "secondary output" labels were free already, measured (B117, PR #167). The thumbnail
  streamer's "thumbnail copy" label (14 bytes) allocated the same way, once per thumbnail frame, and is made once too (PR #169).
- CI: the e2e suite's global timeout is 20 min (was 10): a slow runner takes 7 to over 10 min for the same 52 tests that a fast one
  runs in 3 (B135, PR #171).
- Fixed: a colour or wall slider dragged slower than the engine's round trip could jump to an earlier value for a moment
  mid-drag, when the echo of a value it had passed met the thumb on that value again; while a pointer holds the thumb no
  echo ends what it shows (B136, PR #172).
- Engine: a master display's takeover from the headless compositor now warns when the headless render thread did not stop
  within 1 s, so a tick that still reads the new set shows in the log; that join was not logged before, and in 5.5 days of
  logs no other join on this hardware was seen to fail (B128, PR #173).
- Fixed: a display capture started before the first output was bound excluded nothing of the engine (`excludedApps=0`):
  ScreenCaptureKit lists only processes that own a window-server window, and the engine had none yet. The output
  coordinator now owns a 1×1 window that is never shown, so the engine is listed, and excluded, from its start (B124,
  PR #174).
- Tests: a UDP port for a test is handed out once per process. The kernel assigns ports at random, so two tests that probed
  before either bound could share one, and every unicast datagram then goes to the older listener (measured), which is consistent with the one
  failure of `zeroDropsToZeroAndPacketsBringItBack` seen; its port was not recorded (B115, PR #176).
- CI: the e2e's note for a refused viewer that got no JPEG frame on the runner (B98) now carries the engine's whole `/metrics`
  or the error of reading it, instead of three JPEG counters that read 0 both when no JPEG was made and when the engine did not
  answer; measured: the note comes on the slow runner class only, 27 of the last 59 e2e jobs (B99, PR #178).
- Engine: `/metrics` `preview.streamers` lists every live preview streamer with its own counters, now also the steps between
  a tap and its JPEG (`completions`, `completionErrors`, `encodes`, `jpegStarted`), and `gpuErrors` shows the compositor's tick
  buffers that ended in error; the first full note from a slow CI runner showed 2830 taps encoded and no JPEG encode completed
  or failed, summed over all streamers. With the rows, two slow-runner runs showed the refused viewer's streamer at
  `completions` 126, `encodes` 1, `jpegStarted` 1, `jpegOut` 0: its first `jpegRepresentation` never returned and its preview
  queue is blocked from then on; the H.264 streamers keep up. Not reproduced on hardware (B99, PR #179).
- Engine: a preview JPEG encode that has not returned 3 s after it started is counted (`jpegHung` in `/metrics` `preview.streamers`)
  and the first per streamer logged, so a streamer whose queue is blocked that way says so on any hardware; seen on CI's slow runner class
  only (B99, PR #180).
- Release: the first Developer ID build was notarized (1.0.0-rc.1, zip and dmg accepted, stapled, Gatekeeper: Notarized
  Developer ID). `scripts/notarize.sh`'s own signature check failed before the upload: `grep -q` ended the pipe and `codesign` died
  of SIGPIPE under `pipefail`; it reads the whole output now. RELEASE §5 notes the first run and what a developer Mac that ran
  ad-hoc builds needs (agent re-register, screen grant anew) (B50, PR #182).

## 0.0.1 — Phases 0–7 (2026-10-22 … 2026-10-24)

- Phase 7: LTC/MTC timecode with layer chase, cue list with fades and
  triggers, the complete OSC address map, show mode with readiness checks,
  CITP/MSEX server, Show control and System / Health screens.
- Phase 6: multi-output with blend edges, corner pin and mesh warp, slices,
  masks, test patterns, display identity, Output fixture, Outputs & Mapping
  screen.
- Phase 5: WebSocket state sync with undo, roles and passwords, project
  autosave, H.264/JPEG preview streaming, Layers, Media and Patch / DMX
  screens.
- Phase 4: media library index with thumbnails, ingest queue (ProRes and HAP),
  image sequences, browser upload.
- Phase 3: the full layer feature set (transform, fit, crop, colour, blend
  modes, effects, dissolve, play modes), stills, Syphon, audio, Master fixture.
- Phase 2: ProRes and HAP decode, zero-copy textures, compositor, display
  output, `fanous-bench`.
- Phase 1: Art-Net/sACN, channel map, resolver with source policies, OSC
  server, LTC/MTC decoders, GDTF export, cue fade engine.
- Phase 0: package layout, licenses, CI checks, HTTPS with a generated
  certificate, app bundle script.
