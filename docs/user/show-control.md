<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->

# Show control: cues and timecode

Use this page to run a show from the Show screen, to build cues, and to let
timecode (LTC or MTC) fire them and drive the layers. Driving Fanous without
a console from the UI, OSC, MIDI and MSC, and letting a console browse it
over CITP, is [Remote control](remote-control.md); two Macs playing in
step is [Multi-server sync](multi-server.md). Every control of the Show screen
is in [Show screen](screens/show.md); terms are in the
[glossary](reference/glossary.md#console-protocols-control).

Before you start: open the Show screen (key 6); have media in the library
([Media library](media-library.md)) and the layers patched
([Console setup](console-setup.md)); and when the Show screen shows a
yellow note about Who controls, press **Use Console and Fanous, latest
change wins** once. With the default **Console only** the cue list runs but
the layers keep showing the console ([Remote control](remote-control.md#who-controls)).

![The Show screen: GO with the next cue, the Timecode panel, the cue list with cue 2 current and cue 3 next, OSC on the right](../images/show.png)

Running the show (GO, Back, Go to, the timecode switch) is the operator's
and works while the show is locked. Building cues and the timecode settings
are the programmer's and are refused while the show is locked
([The user interface](ui.md#roles-and-logging-in)).

## Run the show

<img src="images/show-transport.png" width="1396" alt="The GO · Space button with Next: 3 Band walk-in, and Back at the far right">

- **GO · Space** fires the next cue by number after the current one; its
  second line says which ("Next: 3 Band walk-in", or "Next: no further
  cue"). Before the first GO the next cue is the first in the list. Space
  also fires GO, except while you type in a field or a dialog is open;
  after a click on a button Space still means GO. At the last cue GO fires
  nothing and the yellow banner says so ("no next cue"); holding Space or
  pressing GO again keeps that one banner up, it does not stack.
- **Back** fires the cue before the current one, by its own values only: it
  does not undo what later cues set. The next GO then continues after it.
  It sits at the far right so it is not hit by mistake. At the first cue
  (or before any) the banner says "no previous cue".
- A Go to a number no cue has shows the banner "no cue 7" (the Go to
  button itself stays off until the number is a cue's).
- **Cue no.** and **Go to** fire the cue with that number, in any
  direction, and make it current; the caption names the cue or says "no
  such cue".
- Fanous cues track: a cue sets only the values it holds, with its fade,
  and every other value stays where the last cue left it. A cue that must
  take a layer out needs its Intensity at 0. Nothing is released when a
  later cue fires; removing a cue from the list releases what it held.
- Jumping into the middle (Go to, a rehearsal from scene three) does not
  rebuild what the cues before it set. Give the first cue of each section
  every value it needs: folder, file, intensity and dissolve.
- When show mode comes back after a crash or Engine › Restart Engine, the
  cue that was current is current again and every value the cues held is
  back as it was, a fade that was running at its end: no fade runs again
  and no follow fires; Go and Back go where they would have gone. The
  values the UI, OSC and MIDI set come back too, and each clip plays on
  from where it was ([what comes back](show-day-checklist.md#what-comes-back-after-the-engine-stops)).
  The console's values come back with its next packet. A timecode trigger
  that fell while the engine was down does not fire, nor one on the first
  frame it receives: press Go. Any other start has no cue current ("No cue
  fired yet").

## Build a cue

<img src="images/show-cues.png" width="1060" alt="The cue list: Now 2 Welcome · next 3 Band walk-in, the buttons Add cue, Duplicate, Remove, Move up and Move down, and five cues with number, name, fade, trigger, follow and value count">

1. **Add cue**: the new cue gets the number one above the highest whole
   number (cues 1, 2 and 5 give 6; a highest cue 2.5 gives 3) and the name
   "Cue N". Numbers may have decimals (2.5, three at most) and must be
   unique; the editor says "Cue N already exists." when not.
2. **Name** it after what it does, and give it a **Fade (s)**: linear, for
   every continuous value in the cue; 0 cuts.
3. **Add value** for each parameter the cue sets: **Fixture** (Layer 1 to
   N, Master, and the Output and Keystone fixtures that are in the patch),
   **Parameter**, **Value**, and an optional **Fade (s)** for that value
   alone. The range is printed under the field: 0–255 for an 8-bit
   parameter, 0–65535 for a 16-bit one such as Intensity, or a list for a
   parameter with named bands such as Play mode. A value whose fixture or
   parameter no longer exists reads "(missing)": fix or remove it.
4. Changing media with a fade? Give the layer's **Dissolve** value a Fade
   of 0, or set the Dissolve in an earlier cue. Dissolve is the layer
   parameter that sets how long a new file crossfades in; the media
   switches at once and the dissolve is read when the new file's first
   frame is ready, so a Dissolve fading in the same cue is read on its way.
   The same holds for an output's Mapping preset and Mapping fade.
5. **Go to this cue** to test it. Give it a [trigger or a follow](#triggers-and-follows)
   when timecode or the previous cue should fire it.
6. **Duplicate** makes "name (copy)" numbered halfway to the next cue, with
   the fade and the values but not the trigger and follow. **Move up** and
   **Move down** swap numbers with the neighbour, unless one of the two
   holds a trigger out of range or in a form Fanous refuses (see
   [Triggers and follows](#triggers-and-follows)). **Remove** shows a
   toast with Undo for 8 seconds.

A three-cue show, Layer 1 playing folder 1 file 1 and Layer 2 taking over:

| Cue | Fade | Values |
|---|---|---|
| 1 Opening | 2 | Layer 1 Folder 1, Layer 1 File 1, Layer 1 Intensity 65535 |
| 2 Fade out | 3 | Layer 1 Intensity 0 |
| 3 Band | 0 | Layer 2 Folder 1, Layer 2 File 2, Layer 2 Intensity 65535 |

Press GO three times. Cue 2 needs Layer 1's intensity explicitly, because
cue 3 would otherwise leave Layer 1 where cue 1 put it.

<img src="images/cue-editor.png" width="1060" alt="The cue editor for cue 3: number, name, fade, trigger with its Now button and follow, then its values per fixture and parameter">

```mermaid
flowchart TD
  add["Add cue, name, fade"] --> values["Add value per parameter"]
  values --> media{"Does it change Folder or File with a fade?"}
  media -- yes --> dissolve["Give the Dissolve value Fade 0, or set it in an earlier cue"]
  media -- no --> test
  dissolve --> test["Go to this cue"]
  test --> moves{"Does the layer move?"}
  moves -- "no, yellow note on the screen" --> policy["Who controls is Console only: Use Console and Fanous, latest change wins"]
  moves -- "no, no note" --> fixture["A value reads (missing), or the layer has no media: fix the value"]
  moves -- yes --> trig{"Fired by timecode or by the cue before it?"}
  trig -- timecode --> trigger["Trigger hh:mm:ss:ff@rate"]
  trig -- "after the previous cue" --> follow["Follow (s) on the previous cue"]
  trig -- "by hand" --> done["Done"]
```

How a fade runs: a continuous value moves in a straight line from where the
parameter stands when the cue fires to the new one: the last cue value, or a
UI slider, an OSC or MIDI control that took the parameter since; under **Console and
Fanous, latest change wins** also a console fader that moved it last. So cue
1 at 100 %, a fader at 50 %, then a cue that fades to 0 starts at 50 %, not
with a jump back to 100 %. Under highest value wins the fade starts from the
cue, UI, OSC or MIDI value, never from the console's: the console shows on top
only while it is the higher one.
Parameters that are choices (play mode, blend mode, effects, fit, folder,
file, mapping preset) switch when the fade starts. A cue fired during a
fade starts from where the fade is. Under **Console and Fanous, latest
change wins** a running fade holds against the console until it ends.
After that the cue only holds its values: a UI slider or a MIDI control
that moves one of them keeps it until a cue that holds that parameter fires
again (GO, Back, Go to, a follow or a timecode trigger), and so does a
console fader under latest change wins. Under highest value wins a console
value shows only while it is the higher one; under Fanous only the console
has no effect. Releasing a UI or MIDI value gives the parameter back to the
cue.

## Triggers and follows

A **Trigger** fires the cue from timecode: `hh:mm:ss:ff@rate`, for example
`00:01:30:00@25`, each field one or two digits. The rate is the timecode's
frame rate: copy it from the Timecode panel's source line
(`LTC · device · 25 fps`); 24, 25, 29.97df, 29.97ndf and 30 are accepted
(case and spaces in the rate do not matter), and without `@rate` it means
25. The cue editor also takes `;` before the frames and spaces around `@`.
**Now** next to the field puts the timecode showing on the Timecode panel
in it, with its rate; it is greyed while timecode is off or lost.
Use 29.97df (drop frame) only when the source says so. Hours go to 23,
minutes and seconds to 59, and frames count from 0 to one below the rate
(29 at 29.97); 29.97df has no frames 00 and 01 at the start of a minute,
except every tenth minute. Fanous refuses a trigger outside these ranges
or in another form. A trigger an older version stored outside them, or in
a form it took then (a sign as in `+1:00:00:00`, three digits in a field,
more text after a second `@`, the rate `fps2997df`), works as before, but
until you correct it the cue takes no other change ("trigger 00:00:00:99@25
out of range: …", "trigger is hh:mm:ss:ff@rate, …"), and Move up and Move
down do not swap it with a neighbour in either direction ("Correct the
trigger of cue 2 (00:00:00:99@25) before moving: …").
A **Follow (s)** fires the next cue in the list that many
seconds after this one fires, not after its fade ends: a 5 s fade with
Follow 5 fires the next cue as the fade ends. 0 fires it at once; empty is
none.

| Timecode does | The trigger |
|---|---|
| Passes the trigger time while running | Fires; several cues in the same frame fire in number order |
| Starts, after an engine start or a jump back, at the trigger time or up to two frames before it | Nothing fires: the engine takes its first time a frame or two after the start, and a trigger needs a time before it. Write the first trigger at least three frames after the time the timecode starts at |
| Jumps back, or repeats | Nothing fires; the cues after the new position are armed again |
| Jumps forward by 5 s or more in its value | Nothing fires: the cues in between are skipped, not caught up. A pause that resumes at the same value is no jump |
| Is in Freewheel or Lost | Nothing fires; triggers come from decoded frames only. After a gap of less than 5 s in the value, the triggers passed in the gap fire together on the first frame back |
| Passes midnight | Counts as a jump back and arms every cue again |

Start the timecode running before the first trigger and let it play
through. A locate on the playback skips the cues between the old and the
new position, which is intended: MTC sends a locate as its own message,
which fires nothing; LTC has none, so a jump while LTC runs skips only at
5 s or more, and a shorter one fires the cues it passes; one that lands on
a still frame fires nothing. An LTC start or jump counts only once the next
frame continues it, so one damaged frame moves no layer and fires no cue. Fire a skipped cue with Go to. Triggers
use the incoming time as it is: the **Offset** on the Timecode panel moves
the layers that chase timecode, not the triggers, so write the triggers at
the times the timecode really shows. A follow is set each time the cue
fires, so follows chain; a GO, Back or trigger in between replaces the
pending follow. A Follow on the last cue in the list does nothing.

## Timecode

Timecode is a clock, `hh:mm:ss:ff`, that a sound desk, a playback computer
or a console sends out so that everything runs in step. Fanous only
follows one; it has no clock of its own. It arrives as LTC, an audio
signal on one channel of an audio input, or as MTC over MIDI; ask the
sound or playback operator which you get. Timecode does two separate
things: it fires cues whose trigger it passes, and it can make a layer's
video play at the timecode position ("chase"), with Play mode **Timecode**
(channel 5 at 128 to 143): the layer shows the file at `(timecode −
Offset)` at the file's own rate, looped between its In and Out points. Skip
the chase if you only need triggers.

<img src="images/show-timecode.png" width="1060" alt="The Timecode panel: the on/off switch, the readout with its state and frames seen, and the fields Source, Device, Channel, Offset, Start, Layer offset and Freewheel">

While timecode runs (Locked or Freewheel) and a cue's trigger lies ahead,
the panel reads `next trigger: cue 3 · Intro in 8 s` (`1:35` above a
minute), counted up from the time showing, whatever the source.

Setting up LTC:

1. Press **Authorize microphone** under Permissions on the Inputs screen,
   before show mode: LTC needs the Microphone permission, and the readiness
   item **Microphone permission granted** blocks show mode without it while
   the Source is LTC, whatever the switch says
   ([Live inputs](live-inputs.md#permissions)).
2. Plug the LTC feed into an audio input of the Mac. A Dante or AVB
   channel is an input like any other: with Dante Virtual Soundcard the LTC
   channel the sound desk sends over the network shows up as an input
   channel, no audio cable needed. On the Inputs screen, select that input,
   pick the channel (1 is the first) and press **Use for timecode**: Source,
   Device and Channel are set in one step. The same fields are on the Show
   screen's Timecode panel.
3. **Timecode on/off** on. The level meter under the readout shows the LTC
   channel's level in dBFS; "no audio" means the input could not open or
   nothing arrives on that channel. The rate (24, 25, 29.97 drop or
   non-drop, 30) is detected by itself.
4. Done when the state pill reads **Locked** in green, the readout counts,
   and the source line reads `LTC · device · 25 fps`.

Setting up MTC:

1. Connect the MIDI source: a USB interface, or, for a desk or a playback
   computer that sends MTC over the network, a network MIDI session (Audio
   MIDI Setup › MIDI Studio › Network: enable a session and connect the
   sender's), so no MIDI cable is needed. It appears in the MIDI panel's
   source list.
2. Source **MTC (MIDI)**, Device **All sources** or that source; the MIDI
   panel marks it with a "timecode" badge. No permission is needed. MTC
   carries its rate (24, 25, 29.97 drop frame or 30; never 29.97 non-drop).
3. **Timecode on/off** on.
4. Done when the pill reads **Locked** and the source line shows the rate.
   A missing source reads in red under the readout.

With **All sources**, the first source that sends MTC drives the clock;
another takes over only when that one is unplugged or has sent nothing for
the Freewheel time (half a second at least). A locate (the full-frame
message a sender sends when it jumps or parks) sets the time and holds it
there, Locked, until the sender runs again; it fires no trigger. When that
sender is unplugged while it holds, the clock goes Freewheel and then Lost,
counted from the unplug, and keeps its position until the sender sends
again; plugged back in, it stays Lost at that position until then.

<img src="images/show-timecode-mtc.png" width="1060" alt="The Timecode panel with Source MTC (MIDI) and Device All sources, the readout dashed with the state Off and 'No source', and the red line 'no MIDI source connected'">

```mermaid
flowchart TD
  src{"Source?"} -- LTC --> mic{"Microphone permission?"}
  mic -- "not asked" --> auth["Inputs screen: Authorize microphone (not in show mode)"]
  mic -- denied --> settings["System Settings › Privacy & Security › Microphone: allow Fanous"]
  mic -- granted --> dev
  auth --> dev
  settings --> dev["Inputs screen: the input, the channel, Use for timecode"]
  src -- MTC --> midi["Device: All sources or the interface"]
  dev --> on["Timecode on/off on"]
  midi --> on
  on --> level{"LTC: level on the meter?"}
  level -- "no audio" --> wrong["Wrong device or channel, or no feed: check the Inputs screen"]
  level -- yes --> state{"State?"}
  state -- Locked --> ok["Done: triggers fire, layers chase"]
  state -- "Freewheel, then Lost" --> feed["The feed stops or stutters: check the cable and the rate"]
  state -- Off --> sw["The switch is off, or the source is not connected"]
```

```mermaid
stateDiagram-v2
  [*] --> Off
  Off --> Locked: frames arrive, switch on
  Locked --> Freewheel: no new frame for 1.5 update intervals
  Freewheel --> Locked: a frame arrives
  Freewheel --> Lost: no frame for the Freewheel time (2 s)
  Lost --> Locked: a frame arrives
  Locked --> Off: switch off, or Source, Device or Channel changes
  Freewheel --> Off: switch off
  Lost --> Off: switch off
```

| State | Layers that chase | Triggers | Shown |
|---|---|---|---|
| **Locked** (green) | Follow the time (an LTC sender parked on a still frame holds them there) | Fire | Readout runs (stands after an MTC locate or on an LTC still frame); status bar `timecode · locked` |
| **Freewheel** (yellow): the clock keeps counting for a moment after the signal dropped | Keep running at the last rate (after a still frame they stand) | Do not fire | Readout keeps counting (after a still frame it stands) |
| **Lost** (red): no signal for the Freewheel time | Hold their position | Do not fire | Status bar red while the show is locked |
| **Off** | Stand still; other layers play as set | Do not fire | Readout dashed |

| Field | Does |
|---|---|
| **Source**, **Device**, **Channel** | Off, LTC (audio input, with its channel) or MTC (MIDI source) |
| **Offset (frames)** | Subtracted from the incoming time for every layer that chases, one value for the project; the line under it shows it in seconds at the current rate. Not applied to cue triggers |
| **Start (hh:mm:ss:ff)** | The Offset as a timecode at the current rate: type the time the show timecode starts at and the Offset follows; a minus sign is allowed |
| **Layer offset (frames)** | Pick a layer; its own offset is added to the Offset for that layer only, the line under it lists the layers that have one. 0 is none |
| **Freewheel (s)** | How long a dropped signal is bridged before Lost; 2 to start, 0.1 at least |
| **Timecode on/off** | The operator's switch; off, the engine treats the source as Off |

Show timecode usually starts at 01:00:00:00. A layer that chases then
needs an Offset of one hour: type `01:00:00:00` in Start (90000 frames at
25 fps), else it shows the file one hour in, wrapped; the triggers are
written at 01:00:… whatever the Offset. A change of Source, Device,
Channel or the switch restarts the input: the state drops to Off for a
moment and comes back Locked. Offset, Layer offset and Freewheel apply at
once, without a restart. The
settings are the programmer's and are refused while the show is locked,
so set them before you lock.

## Before the show

- Test every cue with **Go to this cue**, with the show's media loaded, and
  the first cue of every section with every value it needs.
- Leave Who controls on a setting that shows Fanous's values, not Console
  only.
- Lock timecode and keep it Locked, with a healthy level on the meter for
  LTC and the Microphone permission granted; write the triggers at the
  incoming time, with three frames to spare after the start.
- Lock the show (L), so a stray click cannot change a cue; GO, Back, Go to
  and the timecode switch keep working.
- After a crash or an engine restart in show mode the current cue, its
  values and the UI, OSC and MIDI values come back and clips play on from
  where they were, up to a second back; a trigger that fell meanwhile does
  not fire: check the picture, press Go for a missed trigger.
- Something wrong on the night: [Troubleshooting](troubleshooting.md).
