<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->

# Show-day checklist

Print the boxes (this page up to "How it works"). Date: ______________
Venue: ______________________ Mac: ______________ Fanous: ______________
Programmer: ______________________ Phone: ______________________

Every readiness item with its threshold and fix is in
[Readiness items](reference/readiness.md); when something is wrong
on the night, [Troubleshooting](troubleshooting.md).

## The day before

- [ ] Every file the show uses in the library, with more than 10 % of the
      library's volume free; on an external disk only on purpose
      (acknowledge the readiness item) ([Media library](media-library.md)).
- [ ] Layers screen: every layer in use shows its file and a green dot.
- [ ] Patch screen: no collisions; every universe in use green with the
      console running ([Console setup](console-setup.md#before-the-show)).
- [ ] Outputs screen: every output bound, blend, warp and masks checked
      with the test patterns ([Outputs and mapping](outputs-and-mapping.md#before-the-show)).
- [ ] Every cue tested with Go to; timecode Locked if used
      ([Show control](show-control.md#before-the-show)).
- [ ] The permissions the show uses granted on the Inputs screen (camera,
      screen recording with an engine restart after it, microphone); they
      cannot be asked in show mode.
- [ ] Sound output device chosen in macOS (System Settings › Sound) and a
      level test on the PA; a replugged HDMI display can switch it. A clap
      check on the outputs: sound against picture; correct it with
      `audio.offsetMs` in `settings.json` and restart the engine
      ([Media library](media-library.md#audio)).
- [ ] A full run in show mode with the show locked, on this Mac.
- [ ] System screen: **Run checks**; the list green except what you
      acknowledge on purpose.
- [ ] A named version saved: System › Project versions › **Save version…**
      ("Day before"); a copy of `~/Library/Application Support/Fanous` and
      of the library on another disk ([Files, ports and the command line](reference/files-and-ports.md)).
- [ ] No macOS update planned before the show.

## Mac settings, once per show machine

- [ ] AC power; cooling and airflow.
- [ ] Automatic login for the show user, and FileVault off, so the engine
      comes back after a power cut without anyone at the keyboard; a desktop
      Mac set to start after a power failure (System Settings › Energy).
- [ ] Display sleep off: System Settings › Lock Screen › Turn display off:
      Never, and "Require password" set to Never. Show mode keeps the
      display awake anyway; any other display sleep warns in the readiness list.
- [ ] Spotlight off for the library's volume: Terminal (Applications ›
      Utilities), `sudo mdutil -i off /` for a library on the internal disk;
      it asks for the Mac's administrator password and prints "Indexing
      disabled". Without that password, acknowledge the item. Spotlight
      Privacy does not count ([Readiness items](reference/readiness.md)).
- [ ] Automatic updates off: System Settings › General › Software Update ›
      Automatic updates.
- [ ] Time Machine off for the show, not only paused.
- [ ] Focus on: Control Centre › Focus › Do Not Disturb; Fanous cannot
      read it.
- [ ] One network interface for the console network: Wi-Fi off when the
      console is on Ethernet, or the universe's Interface set to it (Patch ›
      Universes).
- [ ] Displays extended, not mirrored (the readiness item **Output displays
      not mirrored** warns about an output's display); each output's Mode
      set, so show mode applies it.
- [ ] Firewall allows `fanousd` ([Getting started](getting-started.md#firewall-and-network));
      done when the iPad loads the UI.
- [ ] Engine menu first line reads "Engine <version> running · service
      installed".

The next five keep the output displays dark while the engine is down: during
Engine › Restart Engine, and after a crash until macOS starts it again
(about a second; ten seconds after a crash in its first ten seconds). An
output display then shows what macOS has under the engine's window: the
wallpaper, desktop icons and widgets, the menu bar, the Dock and the pointer.

- [ ] Wallpaper black: System Settings › Wallpaper › Colors, the black
      swatch; check that every output display shows it.
- [ ] Nothing on the desktop: System Settings › Desktop & Dock: Show Items
      and Show Widgets, "On Desktop" off for both.
- [ ] Menu bar hidden: System Settings › Menu Bar › "Automatically hide and
      show the menu bar": Always. With "Displays have separate Spaces" on
      (Desktop & Dock), every display has a menu bar, the outputs too.
- [ ] Dock hidden: System Settings › Desktop & Dock › "Automatically hide
      and show the Dock" on. A hidden Dock comes up on a display whose edge
      the pointer touches, so it stays away only with the next item.
- [ ] The pointer parked on the operator's display, never at the edge of an
      output display.

## Before doors

- [ ] Console sending: every patched universe pill green.
- [ ] Programmer password set (System › Roles and passwords), the "Web UI
      open" notice gone; an operator password when an iPad or a second
      computer is in the room.
- [ ] System screen: **Run checks**; every row green, acknowledged on
      purpose, or manual and checked by you.
- [ ] Show mode on (the status bar's tag, or the switch on the System
      screen); it refuses while an item blocks and names the items.
- [ ] Timecode on and **Locked**, if used.
- [ ] Every Syphon number the cues use is numbered on the Inputs screen
      (Number works in show mode too, but not while the show is locked).
- [ ] Lock the show: L (programmer); the status bar's tag reads **Locked**.
- [ ] "dropped" in the status bar reads 0 for a full minute with a looping
      cue running.
- [ ] A named version saved: **Save version…**, "Doors 19:30"; it works
      while the show is locked.

<img src="images/versions-save.png" width="440" alt="The Save version dialog with the name Doors 19:30, Cancel and Save">

## During the show

- [ ] Watch the status bar: a universe pill red, "dropped" above 0,
      timecode lost, an output lost.
- [ ] Lock the show again after every fix: the status bar's red marks for
      dropped frames, timecode and outputs show only while it is locked.
- [ ] No imports or transcodes: the show lock refuses them, and ingest is
      paused in show mode.
- [ ] Engine died: [the steps below](#the-engine-died-during-the-show).

| Who | May, also while the show is locked |
|---|---|
| Operator (an iPad) | GO, Back, Go to; the timecode switch; show mode on or off; Run checks; Rescan on the Media screen; read every screen |
| Programmer | Everything above, Acknowledge, Release, Save version, cancel or remove an ingest job, unlock (L), the Engine menu on the Mac |

## After the show

- [ ] Leave show mode; unlock the show (L) to edit.
- [ ] System › Logs › **Download** the log if anything odd happened; copy
      it before any restart.
- [ ] Automatic updates and Time Machine back on if you want them.

---

## How it works

### The readiness list

Show mode runs the checks when it turns on, every 30 seconds while it is
on, once after a resumed show mode and after a display mode switch in show
mode; **Run checks** runs them at any time. After an engine start the list
is empty until you run it, unless `project.json` could not be read: then
the engine runs it once by itself. Each row shows the item,
what it found, a fix hint when it is not green, and **Acknowledge** or a
badge. An item that turns red during the show and is not acknowledged shows
on every screen: the status bar reads "not ready: " and the item's title, in
red, as a link to System. An acknowledged item that fails again is in the log
only ("readiness changed in show mode"); the bar stays as it is. Both appear
at the next check, so within 30 seconds. After a resumed show the
acknowledgements are gone, so the first check logs every failing item as
blocking and the bar shows them.

<img src="images/readiness-failed.png" width="1396" alt="The Readiness panel reading not ready: green rows, red rows with Acknowledge for the silent universes, no output bound, Spotlight and automatic updates; Focus as a manual row; display sleep as a yellow warning row">

| Row | Means | Do |
|---|---|---|
| Green dot | OK | Nothing |
| Yellow dot, **warning** | Noted, never blocks | Read the detail; decide |
| Red dot, **Acknowledge** | Failed: blocks show mode | Fix it, or press Acknowledge (programmer; an operator sees it greyed out, "Locked: programmer only") to accept the risk on purpose |
| Yellow dot, **acknowledged**, **Take back** | Failed, accepted | Nothing; it no longer blocks. Take back (programmer, the same button) makes it block again |
| Grey ring, **manual** | Fanous cannot read it | Check it yourself |
| Red dot, **blocking** | Cannot be accepted | Only Supported hardware: use a Mac with a ProRes engine |

An acknowledgement holds for this failure, for this show. It ends when
it is taken back, when show mode is left, at an engine restart, or, only
outside show mode, when the item passes a check (green or warning; a manual,
unreadable result keeps it), so an item that recovers before the show and
fails again needs a new one. In show mode a pass keeps it: items such as
the camera pass only while no cue uses what they check. An item that keeps
failing for another reason, such as another silent universe, stays
acknowledged.

<img src="images/readiness-acknowledged.png" width="1396" alt="The row All outputs bound to their displays with a yellow dot, the badge acknowledged and the Take back button">

```mermaid
flowchart TD
  on["Show mode on"] --> run["The checks run"]
  run --> hard{"Supported hardware fails?"}
  hard -- yes --> stop["Blocking: use another Mac"]
  hard -- no --> fail{"A failed item not acknowledged?"}
  fail -- yes --> refused["Refused: the items are named"]
  refused --> fix["Fix it and Run checks, or Acknowledge (programmer)"]
  fix --> on
  fail -- no --> in["Show mode is on"]
```

<img src="images/show-mode-popover.png" width="321" alt="The popover Cannot enter show mode listing four items with their fix hints, and the buttons Open System and Close">

### Show mode

While show mode is on:

- the Mac does not go to idle sleep (display and system); the engine is
  exempt from App Nap;
- the ingest queue is paused, the cursor hidden over the outputs, every
  display on its output's Mode;
- the log holds warnings and errors only (with "show mode entered" and
  "show mode left"): the info lines are back when you leave
  ([Logs](troubleshooting.md#logs));
- the Layers screen's live pictures come once a second instead of four
  times (a console streaming a layer over CITP keeps four);
- one H.264 preview encoder per canvas: an output or a layer preview shows
  its canvas's stream ("· canvas fallback"), another size the size that
  encodes (the one most previews watch); a preview with nothing on its
  canvas to share keeps its own; each gets its own back when show mode ends;
- a canvas change, a library root change and a version revert are refused
  or wait; entering saved an automatic version when the project changed.

Leaving it resumes ingest and puts the previous display modes back, so the
projectors may blank for a moment.

### What comes back after the engine stops

The engine writes its show-mode state to disk every 30 seconds, with the
current cue and the values the cues hold, which it also writes whenever
the cue list changes (Go, Back, Go to, a follow, a timecode trigger, an
edit of the cue list). Once a second it also writes the values the UI, OSC
and MIDI set and where each layer's clip is, when they changed.

What a resume of show mode brings back:

- The current cue and the values the cues hold, exactly.
- The values the UI, OSC and MIDI set, as they were at most a second
  before the engine stopped. They take part in Who controls as before:
  under **Console and Fanous, latest change wins** the console wins every
  value it sends other than the channel's default, since its first packet
  after the start is a change after them, so a restored UI value can change
  again a moment after the start, when that packet arrives; under **highest
  value wins** the higher one wins for intensity, position and the other
  continuous values, while folder, file, play mode and the other modes go
  by the latest change. The 10 minutes after which UI and MIDI values let
  go of a live console count again from the start.
- Each layer's clip, back at the frame it showed when the state was last
  written: up to a second before the engine stopped, and the time the
  engine was down is not made up, so a clip lined up by eye with music is
  late by about that much. A paused clip stays paused at its frame when
  the pause and the file come from the same place (both from the UI, or
  both from the console), and a clip that had played once to its end stays
  ended. A layer that chases timecode follows its clock instead, and so
  does a sync slave whose master is already heard when its file loads. The
  saved position waits for the layer's first file after the start, at
  most about 15 seconds: a layer whose file is gone, has another length
  now, or that gets no file or another one in that time, starts any file
  cued later at its in point.
- Not back: the console's values until its next packet (sACN about a
  second, Art-Net up to 4 seconds), the logins, and the acknowledgements of
  readiness items.

```mermaid
flowchart TD
  gone["The engine stops in show mode"] --> why{"How?"}
  why -- "crash, or Force Quit" --> auto["macOS starts it again by itself"]
  why -- "Engine › Restart Engine" --> auto
  why -- "Stop Engine, Stop Engine and Quit, a plain quit of fanousd, Log Out, Restart or Shut Down" --> normal["Show mode is left; the next start is normal"]
  why -- "power cut" --> login["After the Mac is up and the show user logged in, the engine starts"]
  auto --> age{"Last write under 2 hours old?"}
  login --> age
  age -- yes --> resume["Back in show mode: display modes kept, ingest paused, cursor hidden, the current cue current again, UI, OSC and MIDI values and clips back"]
  age -- no --> normal
  resume --> banner["Status bar: 'Show mode resumed after the engine restarted at HH:MM'"]
```

After a crash macOS restarts the engine at once, or after 10 seconds when
it crashed within 10 seconds of starting. A locked show stays locked. A
crash that nobody restarts keeps the show-mode file: an engine started
within two hours of the last write resumes show mode, a later one starts
normally and removes the file. After a crash the System screen's banner adds
"The engine stopped uncleanly during the show; check the outputs and the
log."; after a deliberate Restart Engine it adds "Engine › Restart Engine
kept show mode on; check the outputs." instead.

### The engine died during the show

1. Operator, iPad: the red "Connection lost" banner. Wait 15 seconds; the
   engine restarts by itself. Done when the status bar reads "Show mode
   resumed after the engine restarted at HH:MM" and the projectors show a
   picture.
2. Every iPad logs in again: the logins did not survive the restart. The
   app window on the Mac needs no login.
3. Operator: the cue that was current is current again with the values
   the cues held and the values set from the UI, OSC and MIDI; clips play
   on from where they were, up to a second back, and a timecode trigger
   that fell meanwhile did not fire. Check the picture; Go fires the next
   cue.
4. Programmer, on the System screen: the red banner "Show mode is on with
   blocking items" when an acknowledged item failed again; acknowledgements
   did not survive either. Acknowledge them again.
5. Not back after 30 seconds: at the Mac, Engine › **Restart Engine**. Still
   nothing: [Troubleshooting](troubleshooting.md#the-ui-says-the-engine-is-unreachable).
6. After the show: download the log, and look in
   `~/Library/Logs/DiagnosticReports` for a crash report of `fanousd`.
