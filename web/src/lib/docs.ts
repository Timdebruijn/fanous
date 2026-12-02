// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
// Shapes of the `project` and `live` documents the engine publishes (DESIGN.md §11.2). The engine is the
// source of truth; every field here is optional-safe in the screens because a patch may arrive mid-render.

export interface PatchEntry {
  fixture: string; // "Layer 3", "Master", "Output 1"
  universe: string; // "artnet:0.0.1", "sacn:3"
  address: number; // 1-based
}

import type { CanvasConfig, DisplayDoc, OutputConfig, OutputStatusDoc } from './outputs';
import type { WallConfig } from './walls';

export interface ProjectDoc {
  schema: number;
  name: string;
  showLock: boolean;
  layerCount: number;
  patch: PatchEntry[];
  policy: 'dmx' | 'internal' | 'ltp' | 'htp';
  library: { root: string };
  canvases: CanvasConfig[];
  /** layer number → canvas id; a layer not listed is on canvas 1 (`layer.set`) */
  layerCanvas?: Record<string, number>;
  /** Syphon numbering by folder 0 file "150"–"169" (B69): written by the engine, freed by `syphon.forget` */
  syphon?: Record<string, { app: string; server: string }>;
  /** Camera and capture card numbering by folder 0 file "1"–"20" (B73): written by the engine, freed by `capture.forget` */
  capture?: Record<string, { uid: string; name: string; model?: string }>;
  /** per-universe receive settings (`universe.set`, B28); a universe without an entry runs the defaults */
  universes?: UniverseSettingsDoc[];
  outputs: OutputConfig[];
  /** projector walls (`wall.*`, DESIGN §9.9); absent in projects saved before walls existed */
  walls?: WallConfig[];
  /** cue list (DESIGN §15.2): fixture and parameter by name, raw DMX values */
  cues: CueDoc[];
  timecode: TimecodeSettingsDoc;
  /** MIDI control (DESIGN §15.4, B36); absent until first set */
  midi?: MIDISettingsDoc;
  ui: Record<string, unknown>;
}

export interface UniverseSettingsDoc {
  id: string; // "artnet:0.0.1", "sacn:3"
  protocol: 'artnet' | 'sacn' | 'both';
  interface: string; // "any", "en0" or an IPv4 address
  holdOnLoss: 'hold' | 'zero' | 'internal';
  lossTimeout: number; // seconds
  sacnPriorityMode: 'highest' | 'htp';
  artnetMerge?: 'standby' | 'htp' | 'ltp'; // two Art-Net senders (B502); absent = standby
  pair: string; // the other protocol's universe
}

export interface CueValueDoc {
  fixture: string; // "Layer 3" | "Master" | "Output 1"
  parameter: string; // parameter key, e.g. "intensity", "playMode"
  raw: number;
  fade?: number; // seconds, overrides the cue's fade
}

export interface CueDoc {
  id: string;
  number: number;
  name: string;
  fade: number; // seconds
  values: CueValueDoc[];
  trigger?: string | null; // "hh:mm:ss:ff@25" (rates: 24, 25, 29.97df, 29.97ndf, 30)
  follow?: number | null; // seconds after which the next cue fires
}

export interface TimecodeSettingsDoc {
  source: 'off' | 'ltc' | 'mtc';
  device: string | null;
  channel: number;
  offset: number; // frames
  freewheel: number; // seconds
  layerOffsets: Record<string, number>; // layer number → frames
  enabled?: boolean | null; // the operator's switch; missing or null = on
}

export interface MIDIMappingDoc {
  id: string;
  source?: string | null; // MIDI source name; missing = any source
  channel: number; // 1–16, 0 = any
  kind: 'note' | 'cc' | 'cc14' | 'pc';
  number?: number | null; // note / controller (cc14: MSB 0–31) / program; missing on pc = any program
  target: string; // "cue.go" | "cue.back" | "cue.goto" | "fixture:Layer 3/intensity" | "master/intensity"
  cue?: number | null; // cue.goto
  curve: 'linear' | 'toggle';
  pickup: boolean;
  low: number; // 0–1 of the parameter's range
  high: number;
}

export interface MIDISettingsDoc {
  source?: string | null; // missing or null = every source
  mscDevice: number; // 0–111; the all-call 127 is always answered
  mscFormat?: number | null; // MSC command format answered; missing/null = video 0x30–0x3F; all-types 0x7F always
  map: MIDIMappingDoc[];
}

export interface ResolvedParameter {
  key: string;
  name: string;
  raw: number;
  physical: number;
  label: string;
  unit: string;
  source: 'none' | 'dmx' | 'cue' | 'osc' | 'ui' | 'midi';
}

export interface UniverseInfo {
  id: string;
  active: boolean;
  packets: number;
  source: string;
  ageSeconds: number; // -1 = never seen
  conflict?: boolean; // two Art-Net senders, the first in control and the other standby (B306); false while they merge (B502); always sent
  /** B347: what the engine's caps did on this universe since it started; absent when nothing */
  limits?: UniverseLimits;
}

/** Packets of new sACN sources refused (16 per universe), sACN sources replaced by a higher priority, packets of a third
 * Art-Net sender ignored (a universe takes two): per kind the count since the engine started and the seconds
 * since the last one; absent: never. */
export interface UniverseLimits {
  sourcesRefused?: LimitCount;
  sourcesReplaced?: LimitCount;
  sendersIgnored?: LimitCount;
}

export interface LimitCount {
  count: number;
  ageSeconds: number;
}

export interface LayerStatus {
  index: number; // 1-based
  folder: number;
  file: number;
  name: string | null; // resolved file name, "Syphon: …" for live inputs
  kind: 'movie' | 'still' | 'live' | 'none' | 'missing';
  codec: string;
  width: number;
  height: number;
  fps: number;
  frames: number;
  /** Non-square pixels (B147): `width` is the shown width; null (or absent, engines before B147) means 1. */
  pixelAspect?: number | null;
  frame: number; // current frame index
  error: string | null;
  /** The layer plays with less than its file holds ("plays without sound: …", B471); absent from engines before B471. */
  warning?: string | null;
  /** Layer channel 51 (B60, DESIGN §23); absent from engines before B60. */
  sync?: LayerSyncDoc;
  /** A camera or display the layer has open (B73): counters since the session started; null otherwise. */
  capture?: { frames: number; dropped: number; outOfBuffers: number; unusable: number } | null;
}

/** A group's master as the engine saw it; `name` only for a master on the engine's own machine. */
export interface SyncMasterDoc {
  machine: string;
  layer: number;
  name?: string;
}

/** `live.layers[n].sync`: state, offset and master only for a slave; state null = no movie playing on it. */
export interface LayerSyncDoc {
  role: 'off' | 'master' | 'slave';
  group?: number;
  state?: 'locked' | 'freewheel' | 'lost' | 'noMaster' | 'conflict' | null;
  offsetMs?: number;
  master?: SyncMasterDoc | null;
}

/** `live.sync`: this machine's id, the settings, packet totals, the fresh master per group ("1"–"8"), groups with two masters. */
export interface SyncLiveDoc {
  machine: string;
  interface: string;
  port: number;
  target: string;
  packetsIn: number;
  packetsOut: number;
  /** Packets dropped on a full send buffer (B123); absent from engines before it. */
  packetsDropped?: number;
  decodeErrors: number;
  /** Packets with this machine's id that its own sender did not send: another Mac with a copied install-uuid (B179); absent from engines before it. */
  sameIdPackets?: number;
  /** "10.0.0.12:52311": the last such packet's sender while it is less than 60 s old, as the readiness item `syncid` (B540); absent otherwise and from engines before it. */
  sameIdFrom?: string;
  masters: Record<string, SyncMasterDoc>;
  conflicts: number[];
}

/** A Syphon server of another app as folder 0 file 150–169 (B61); a gone server keeps its number, running false. */
export interface SyphonServerDoc {
  file: number;
  app: string;
  server: string; // "" = the app's only, unnamed server
  running: boolean;
  /** from the project and not announced since the engine started (B69) */
  gone?: true;
}

/** A camera or capture card (folder 0 files 1–20) or a display (21–28), numbered like a Syphon server (B73, DESIGN §8.2.1). */
export interface CaptureSourceDoc {
  file: number;
  name: string;
  running: boolean;
  /** from the project and not seen since the engine started */
  gone?: true;
  /** connected but opened by another app (Continuity Camera in FaceTime), sent with running true; devices only (a display has none) */
  inUse?: true;
}

/** `live.capture` (B73 step 2): absent from engines before it; `screens` and `permissions` may be missing from a partial feed. */
export interface CaptureLiveDoc {
  devices: CaptureSourceDoc[];
  screens?: CaptureSourceDoc[];
  permissions?: { camera: 'granted' | 'denied' | 'notDetermined'; screen: 'granted' | 'denied'; microphone?: 'granted' | 'denied' | 'notDetermined' };
}

/** `live.osc.refused` (B210): command as its OSC message (MIDI cue actions too), the error code and reason, `at` Unix seconds. */
export interface OSCRefusalDoc {
  command: string;
  code: string;
  reason: string;
  at: number;
}

/** `live.audio.outputs[n]` (B4): an output device as CoreAudio names it, with the UID `audio.set` takes. */
export interface AudioOutputDeviceDoc {
  uid: string;
  name: string;
  channels: number;
  /** the system default output, which a device of null uses */
  default?: true;
}

/** `live.audio.output` (B4): settings.json `audio` and its state. `missing`: the chosen device is not connected, so
 * nothing plays (never the system default instead); `error`: why the output did not open the last time it tried. */
export interface AudioOutputDoc {
  device: string | null;
  offsetMs: number;
  state: 'default' | 'connected' | 'missing';
  error: string | null;
}

/** `live.audio.inputs[n]` (B137): an input device as CoreAudio names it. */
export interface AudioInputDoc {
  name: string;
  channels: number;
  /** the system default input, which a timecode device of null uses */
  default?: true;
}

export interface IngestJobDoc {
  id: string;
  source: string;
  destination: string;
  kind: unknown;
  state: unknown; // {queued:{}} | {running:{progress}} | {done:{}} | {failed:{_0}} | {cancelled:{}}
  queuedAt?: string;
  /** B267: a remark on a finished job (the original left in place after an engine stop); the job stays until removed */
  note?: string;
}

export interface LiveDoc {
  /** What renders (B31); pending = the project asks for another canvas (deferred in show mode); error = last failed switch. Absent before the first live update. */
  canvas?: { width: number; height: number; fps: number; canvases?: { id: number; width: number; height: number }[]; pending: boolean; error: string | null } | null;
  engine: { version: string; chip: string; uptimeSeconds: number; rendering: boolean };
  metrics: {
    frames: number;
    missed: number;
    late: number;
    textureMisses: number;
    /** Movie pictures queued with a frame other than their clock's in the last second (B371, B384); absent from older engines. */
    staleFrames?: number;
    cpuP50: number;
    cpuP99: number;
    gpuP50: number;
    gpuP99: number;
    dmxP99: number;
  };
  dmx: {
    universes: UniverseInfo[];
    fixtures: Record<string, ResolvedParameter[]>;
    policies: Record<string, string>;
    internalValues: Record<string, { key: string; raw: number; source: string }[]>;
    /** Seconds until a fixture's UI values are released; only fixtures whose console is being received (B27). */
    uiExpiresIn: Record<string, number>;
    /** B347: packets of universes refused past the 256 the engine holds, since it started; absent when none */
    universesRefused?: { packets: number; ageSeconds: number };
  };
  layers: LayerStatus[];
  ingest: IngestJobDoc[];
  library: { root: string; rootExists: boolean; folders: number; fileCount: number; invalidCount: number; scannedAt: number };
  clients: { count: number; lagging: number };
  security: { webUIOpen: boolean };
  displays: DisplayDoc[];
  outputs: OutputStatusDoc[];
  timecode: {
    state: 'off' | 'locked' | 'freewheel' | 'lost';
    source: string;
    value: string;
    rate: string;
    frames: number;
    seen: number;
    error: string | null;
    device: string;
    /** the LTC channel's peak over the last tenth of a second in dBFS (B137); null while LTC is not open or no audio
     * has arrived for half a second */
    level?: number | null;
  };
  cue: { current: number | null; currentName: string | null; next: number | null; nextName: string | null; fading: boolean; count: number };
  /** resumedAt: epoch seconds when show mode came back by itself at engine start; null otherwise. resumedRestart: that start
   *  followed a deliberate Restart Engine, not an unclean stop (absent from engines before B181). */
  show: { mode: boolean; checkedAt: number; ready: boolean; readiness: ReadinessItemDoc[]; resumedAt?: number | null; resumedRestart?: boolean };
  system: {
    thermal: 'nominal' | 'fair' | 'serious' | 'critical';
    onAC: boolean;
    power: string;
    memoryFreeFraction: number;
    memoryGB: number;
    os: string;
    host: string;
    addresses: string[];
    /** every IPv4 interface address, loopback included (universe Interface choices); broadcast and multicast: usable for sync */
    interfaces?: { name: string; address: string; broadcast?: boolean; multicast?: boolean }[];
    port: number;
    tlsFingerprint: string;
    bonjour: string;
    /** B183: every listener the engine started (HTTPS, Art-Net, sACN, OSC, CITP; HTTPS alone with --no-network); error:
     * why it does not listen ("…, trying again"), null while it does. Absent from an older engine. */
    listeners?: ListenerDoc[];
  };
  /** refused (B210): the last OSC or MIDI command the engine refused, as its OSC message, replaced by a newer one; null
   * once that command is accepted from OSC/MIDI, 60 s after its last logged refusal, or (show.mode) once show mode is on. */
  osc: { port: number; recent: { at: number; command: string }[]; refused: OSCRefusalDoc | null; midiSources: string[] };
  /** Audio input devices (B137): name, input channels, the system default marked; output devices and the output setting
   * (B4; absent from older engines, output null while nothing renders). */
  audio?: { inputs: AudioInputDoc[]; outputs?: AudioOutputDeviceDoc[]; output?: AudioOutputDoc | null };
  /** MIDI control input: sources listened to, the last message ("source · ch 1 · note 36 on · 127"), learn state;
   * error also lists map entries that cannot be read or cannot work. */
  midi: {
    connected: string[];
    last: string | null;
    lastAt: number | null;
    learning: { target: string; cue: number | null } | null;
    learned: string | null;
    error: string | null;
  };
  /** CITP/MSEX media-server side: TCP port advertised by PLoc, connected consoles, open streams. */
  citp: { port: number; clients: string[]; streams: number; multicast: string[]; /** PLoc datagrams dropped on a full send buffer (B123) */ beaconsDropped?: number };
  /** Project versions (B23): when the last automatic version was saved (epoch s, null = none) and a counter bumped on every save or delete. */
  versions?: { lastAutomatic: number | null; serial: number } | null;
  /** Other apps' Syphon servers, numbered in folder 0 (B61). Absent from engines before B61. */
  syphon?: { servers: SyphonServerDoc[]; /** running servers without a number, "App/Server": not picked yet (B343) or past the 20 numbers (B69); `syphon.number` takes one */ unnumbered?: string[] };
  /** Cameras, capture cards and displays in folder 0 with the permissions (B73). Absent from engines before B73 step 2. */
  capture?: CaptureLiveDoc;
  /** Multi-server sync (B60); null without rendering, absent from engines before B60. */
  sync?: SyncLiveDoc | null;
  /** The watchdog's exit bound in seconds, null = off (B283, `watchdog.set`); absent from older engines. */
  watchdog?: { exitAfterSeconds: number | null };
}

export interface ListenerDoc {
  name: string;
  error: string | null;
}

export interface ReadinessItemDoc {
  id: string;
  title: string;
  state: 'ok' | 'warn' | 'fail' | 'manual' | 'hard';
  detail: string;
  fix: string;
  acknowledged: boolean;
}

/** Puts back the top-level keys a patch removed (the undo of the first `timecode.set` removes `/timecode`, which a
 * new project lacks): the screens read them without a guard. */
export function restoreKeys(doc: Record<string, unknown>, defaults: object): void {
  for (const key of Object.keys(defaults)) if (!(key in doc)) doc[key] = structuredClone((defaults as Record<string, unknown>)[key]);
}

export const emptyProject: ProjectDoc = {
  schema: 1,
  name: '',
  showLock: false,
  layerCount: 0,
  patch: [],
  policy: 'dmx',
  library: { root: '' },
  canvases: [],
  layerCanvas: {},
  outputs: [],
  cues: [],
  timecode: { source: 'off', device: null, channel: 0, offset: 0, freewheel: 2, layerOffsets: {} },
  ui: {},
};

export const emptyLive: LiveDoc = {
  engine: { version: '', chip: '', uptimeSeconds: 0, rendering: false },
  metrics: { frames: 0, missed: 0, late: 0, textureMisses: 0, staleFrames: 0, cpuP50: 0, cpuP99: 0, gpuP50: 0, gpuP99: 0, dmxP99: 0 },
  dmx: { universes: [], fixtures: {}, policies: {}, internalValues: {}, uiExpiresIn: {} },
  layers: [],
  ingest: [],
  library: { root: '', rootExists: false, folders: 0, fileCount: 0, invalidCount: 0, scannedAt: 0 },
  clients: { count: 0, lagging: 0 },
  security: { webUIOpen: false },
  displays: [],
  outputs: [],
  timecode: { state: 'off', source: '', value: '--:--:--:--', rate: '25', frames: 0, seen: 0, error: null, device: '' },
  cue: { current: null, currentName: null, next: null, nextName: null, fading: false, count: 0 },
  show: { mode: false, checkedAt: 0, ready: false, readiness: [], resumedAt: null, resumedRestart: false },
  system: { thermal: 'nominal', onAC: true, power: '', memoryFreeFraction: 1, memoryGB: 0, os: '', host: '', addresses: [], port: 8443, tlsFingerprint: '', bonjour: '' },
  osc: { port: 8000, recent: [], refused: null, midiSources: [] },
  audio: { inputs: [], outputs: [], output: null },
  midi: { connected: [], last: null, lastAt: null, learning: null, learned: null, error: null },
  citp: { port: 0, clients: [], streams: 0, multicast: [] },
};
