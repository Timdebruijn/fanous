// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
// Pure helpers of the System / Health screen: clocks, readiness verdicts, the /metrics summary, the frame-time
// sparkline and the log filter. The screen stays thin so everything that can go wrong is tested here.
import type { ListenerDoc, ReadinessItemDoc } from './docs';
import { clamp01 } from './outputs';
import type { Role } from './protocol';

export const OPERATOR_TITLE = 'Locked: operator or programmer';
export const ROLES: readonly Role[] = ['monitor', 'operator', 'programmer'];

/** Text colour of a stat: '' is the neutral colour (red = look now, yellow = attention). */
export type Tone = '' | 'yellow' | 'red';
export type DotTone = 'green' | 'yellow' | 'red' | 'off';

/** Two digits: 7 → "07". */
export const pad2 = (n: number) => String(n).padStart(2, '0');

/** A count with its noun: 1 → "1 layer", 2 → "2 layers"; `many` for an irregular plural ("canvases"). */
export const plural = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;

/** The number typed into `el`, or null when it is blank, not a finite number, or below `min`. */
export function typedNumber(el: HTMLInputElement, min = -Infinity): number | null {
  const n = Number(el.value);
  return el.value.trim() === '' || !Number.isFinite(n) || n < min ? null : n;
}

const finite = (v: unknown): number => (typeof v === 'number' && Number.isFinite(v) ? v : 0);

/** System › Network's Listeners lines (B183): one per listener the engine started, yellow while it is down; "—" when
    the engine sends none (an older engine). */
export function listenerLines(listeners: readonly ListenerDoc[] | undefined): { text: string; tone: Tone }[] {
  if (!listeners?.length) return [{ text: '—', tone: '' }];
  return listeners.map((l) => (l.error === null ? { text: `${l.name} listening`, tone: '' } : { text: `${l.name} not listening: ${l.error}`, tone: 'yellow' }));
}

/** The CITP line while CITP has no port: "not listening" while it runs with its listener down, else "not running". */
export function citpIdleText(listeners: readonly ListenerDoc[] | undefined): string {
  return listeners?.some((l) => l.name === 'CITP' && l.error !== null) ? 'not listening' : 'not running';
}

/** The notice after show mode came back by itself (engine crash or kill); null when it was entered by hand. */
export function resumedText(resumedAt: number | null | undefined): string | null {
  if (!resumedAt || !(resumedAt > 0)) return null;
  const d = new Date(resumedAt * 1000);
  return `Show mode resumed after the engine restarted at ${clock(d)}`;
}

/** What the status bar's red "not ready: …" names while show mode is on and an item blocks, failing unacknowledged or hard
    (B185): the first title, the condition that should hold, and how many more. An acknowledged failure is not shown. */
export function blockingNote(showMode: boolean, blocking: readonly { title: string }[]): string | null {
  if (!showMode || blocking.length === 0) return null;
  return `${blocking[0].title}${blocking.length > 1 ? ` + ${blocking.length - 1} more` : ''}`;
}

/** The banner's second sentence: a deliberate Restart Engine (B181) or an unclean stop; an engine without the field reads as unclean. */
export function resumedDetail(restart: boolean | undefined): string {
  return restart ? 'Engine › Restart Engine kept show mode on; check the outputs.' : 'The engine stopped uncleanly during the show; check the outputs and the log.';
}

/** "h:mm:ss" */
export function formatClock(seconds: number): string {
  const s = Math.max(0, Math.floor(finite(seconds)));
  return `${Math.floor(s / 3600)}:${pad2(Math.floor((s % 3600) / 60))}:${pad2(s % 60)}`;
}

/** "hh:mm", or "hh:mm:ss" with `seconds`, in local time on a 24-hour clock. */
export function clock(d: Date, seconds = false): string {
  return d.toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit', second: seconds ? '2-digit' : undefined });
}

/** "hh:mm:ss" in local time for a stamp in epoch seconds; 0 means it never happened. */
export function stampText(epochSeconds: number): string {
  return epochSeconds > 0 ? clock(new Date(epochSeconds * 1000), true) : 'never';
}

/** "M4 Max · macOS 27.0 · engine 0.7.0 · up 1:02:03"; parts the engine has not published yet are left out. */
export function headerCaption(parts: { chip: string; os: string; version: string; uptimeSeconds: number }): string {
  return [parts.chip, parts.os, parts.version && `engine ${parts.version}`, `up ${formatClock(parts.uptimeSeconds)}`].filter(Boolean).join(' · ');
}

/** "never" for the engine's -1, else seconds with one decimal. */
export function ageText(seconds: number): string {
  return seconds < 0 ? 'never' : `${seconds.toFixed(1)} s`;
}

/** "62 % free · 64 GB" */
export function memoryText(freeFraction: number, gb: number): string {
  const free = `${Math.round(clamp01(finite(freeFraction)) * 100)} % free`;
  return gb > 0 ? `${free} · ${gb} GB` : free;
}

export function thermalTone(thermal: string): DotTone {
  if (thermal === 'nominal') return 'green';
  return thermal === 'serious' || thermal === 'critical' ? 'red' : 'yellow';
}

export function outputTone(state: string): DotTone {
  return state === 'bound' ? 'green' : state === 'lost' ? 'red' : 'off';
}

/** One permission row on the Inputs screen (B73, DESIGN §12.1): dot, word, whether Authorize shows, and the caption.
 * Missing, the dot is yellow only while an input of the kind is in use (`inUse`): a layer shows a camera or display
 * (the readiness items of B122 also count `--scene` entries, which the UI does not see), or timecode is set to LTC. 
 * A screen grant applies to a new engine process (B125). An unknown state reads as denied but keeps its own word. */
export function permissionRow(kind: 'camera' | 'screen' | 'microphone', state: string, inUse: boolean): { tone: DotTone; word: string; authorize: boolean; caption: string | null } {
  if (state === 'granted') return { tone: 'green', word: 'granted', authorize: false, caption: null };
  const word = state === 'notDetermined' ? 'not asked' : state;
  const caption = kind === 'screen' ? 'opens System Settings › Privacy & Security › Screen & System Audio Recording: allow Fanous, then Engine › Restart Engine' : null;
  return { tone: inUse ? 'yellow' : 'off', word, authorize: true, caption };
}

/** Dot colour and word of one readiness row (the word is the accessible name of the dot). */
export function readinessBadge(item: Pick<ReadinessItemDoc, 'state' | 'acknowledged'>): { tone: DotTone; label: string } {
  if (item.state === 'ok') return { tone: 'green', label: 'ok' };
  if (item.state === 'warn') return { tone: 'yellow', label: 'warning' };
  if (item.state === 'hard') return { tone: 'red', label: 'blocking' };
  if (item.state === 'fail') return item.acknowledged ? { tone: 'yellow', label: 'acknowledged' } : { tone: 'red', label: 'failed' };
  return { tone: 'off', label: 'manual' };
}

export interface ReadinessSummary {
  status: 'unchecked' | 'ready' | 'notReady';
  /** hard failures and failures nobody acknowledged: they refuse show mode */
  blocking: ReadinessItemDoc[];
}

export function readinessSummary(items: readonly ReadinessItemDoc[], checkedAt: number): ReadinessSummary {
  const blocking = items.filter((i) => i.state === 'hard' || (i.state === 'fail' && !i.acknowledged));
  return { status: blocking.length > 0 ? 'notReady' : checkedAt > 0 ? 'ready' : 'unchecked', blocking };
}

export interface AudioMetrics {
  callbacks: number;
  underruns: number;
  corrections: number;
  maxDriftMs: number;
}

export interface PreviewMetrics {
  framesIn: number;
  framesOut: number;
  skipped: number;
}

/** `GET /metrics`: the 1-second summary (Engine.swift). `audio` and `preview` exist only while those subsystems run. */
export interface Metrics {
  frames: number;
  missed: number;
  late: number;
  textureMisses: number;
  staleFrames: number;
  cpuMsP50: number;
  cpuMsP99: number;
  cpuMsMax: number;
  gpuMsP50: number;
  gpuMsP99: number;
  gpuMsMax: number;
  dmxToPhotonMsP50: number;
  dmxToPhotonMsP99: number;
  dmxSamples: number;
  windowSeconds: number;
  clients: number;
  lagging: number;
  showMode: boolean;
  uptimeSeconds: number;
  audio: AudioMetrics | null;
  preview: PreviewMetrics | null;
}

function numbers<K extends string>(value: unknown, keys: readonly K[]): Record<K, number> | null {
  if (typeof value !== 'object' || value === null) return null;
  const o = value as Record<string, unknown>;
  return Object.fromEntries(keys.map((k) => [k, finite(o[k])])) as Record<K, number>;
}

/** Anything missing or malformed becomes 0 (or null for the optional groups): a half-answered poll never throws. */
export function parseMetrics(value: unknown): Metrics {
  const o = (typeof value === 'object' && value !== null ? value : {}) as Record<string, unknown>;
  const n = (key: string) => finite(o[key]);
  return {
    frames: n('frames'), missed: n('missed'), late: n('late'), textureMisses: n('textureMisses'), staleFrames: n('staleFrames'),
    cpuMsP50: n('cpuMsP50'), cpuMsP99: n('cpuMsP99'), cpuMsMax: n('cpuMsMax'),
    gpuMsP50: n('gpuMsP50'), gpuMsP99: n('gpuMsP99'), gpuMsMax: n('gpuMsMax'),
    dmxToPhotonMsP50: n('dmxToPhotonMsP50'), dmxToPhotonMsP99: n('dmxToPhotonMsP99'), dmxSamples: n('dmxSamples'),
    windowSeconds: n('windowSeconds'), clients: n('clients'), lagging: n('lagging'),
    showMode: o.showMode === true, uptimeSeconds: n('uptimeSeconds'),
    audio: numbers(o.audio, ['callbacks', 'underruns', 'corrections', 'maxDriftMs']),
    preview: numbers(o.preview, ['framesIn', 'framesOut', 'skipped']),
  };
}

export interface Tile {
  id: string;
  value: string;
  caption: string;
  note?: string;
  tone: Tone;
}

/** The status bar's addition to "dropped": " · N stale" while the last second had stale frames (B384), else nothing. */
export function staleCaption(staleFrames: number | undefined): string {
  return staleFrames && staleFrames > 0 ? ` · ${staleFrames} stale` : '';
}

/** Dropped frames are a "look now" in show mode only; before the show they are just worth knowing. */
export function droppedTone(dropped: number, showMode: boolean): Tone {
  return dropped > 0 ? (showMode ? 'red' : 'yellow') : '';
}

/** The stat tiles of the Live metrics panel; `null` (nothing received yet) renders dashes. `previous` is the poll before
 * `m`: stale frames turn yellow only when both had some, since about one per layer at a retrigger, a seek or a play
 * mode switch is by design (B371) and a decoder that stays behind shows up in every second. */
export function metricTiles(m: Metrics | null, showMode: boolean, previous: Metrics | null = null): Tile[] {
  const ms = (v: number) => v.toFixed(1);
  const triple = (a: number, b: number, c: number) => (m ? `${ms(a)} / ${ms(b)} / ${ms(c)}` : '—');
  const dropped = m ? m.missed + m.late : 0;
  const fps = m ? Math.round(m.windowSeconds > 0 ? m.frames / m.windowSeconds : m.frames) : 0;
  return [
    { id: 'fps', value: m ? String(fps) : '—', caption: 'fps · frames in the last second', tone: '' },
    { id: 'dropped', value: m ? String(dropped) : '—', caption: m ? `dropped · missed ${m.missed} + late ${m.late}` : 'dropped · missed + late', tone: droppedTone(dropped, showMode) },
    { id: 'gpu', value: triple(m?.gpuMsP50 ?? 0, m?.gpuMsP99 ?? 0, m?.gpuMsMax ?? 0), caption: 'GPU ms · p50 / p99 / max', tone: '' },
    { id: 'cpu', value: triple(m?.cpuMsP50 ?? 0, m?.cpuMsP99 ?? 0, m?.cpuMsMax ?? 0), caption: 'CPU ms · p50 / p99 / max', tone: '' },
    {
      id: 'dmx',
      value: m ? (m.dmxSamples > 0 ? `${ms(m.dmxToPhotonMsP50)} / ${ms(m.dmxToPhotonMsP99)}` : '—') + ` (${m.dmxSamples})` : '—',
      caption: 'DMX to photon ms · p50 / p99 (samples)',
      note: 'display scan-out not included',
      tone: '',
    },
    { id: 'textureMisses', value: m ? String(m.textureMisses) : '—', caption: 'texture misses', tone: m && m.textureMisses > 0 ? 'yellow' : '' },
    { id: 'staleFrames', value: m ? String(m.staleFrames) : '—', caption: 'stale frames', tone: m && m.staleFrames > 0 && (previous?.staleFrames ?? 0) > 0 ? 'yellow' : '' },
    { id: 'clients', value: m ? String(m.clients) : '—', caption: m ? `clients · ${m.lagging} lagging` : 'clients · lagging', tone: m && m.lagging > 0 ? 'yellow' : '' },
    {
      id: 'preview',
      value: m?.preview ? `${m.preview.framesIn} / ${m.preview.framesOut} / ${m.preview.skipped}` : '—',
      caption: m && !m.preview ? 'preview frames · no encoder running' : 'preview frames · in / out / skipped',
      tone: '',
    },
    {
      id: 'audio',
      value: m?.audio ? `${m.audio.underruns} / ${m.audio.corrections} / ${m.audio.maxDriftMs.toFixed(1)} ms` : '—',
      caption: m && !m.audio ? 'audio · no mixer running' : 'audio · underruns / corrections / max drift',
      tone: m?.audio && m.audio.underruns > 0 ? 'yellow' : '',
    },
  ];
}

/**
 * Polyline points for a sparkline in a `width` x `height` box (2 px of padding so a 2 px stroke is not clipped).
 * The scale is the larger of `ceil` (e.g. the frame budget) and the data, so a calm trace stays low; `refY` is the
 * y of `ceil` for a reference line (null without one). Fewer than two values draw nothing.
 */
export function sparkline(values: readonly number[], width: number, height: number, ceil = 0): { points: string; refY: number | null } {
  const top = 2;
  const span = height - 2 * top;
  const max = Math.max(ceil, ...values, 0.001);
  const y = (v: number) => (top + span - (Math.max(0, v) / max) * span).toFixed(1);
  const step = values.length > 1 ? width / (values.length - 1) : 0;
  return {
    points: values.length < 2 ? '' : values.map((v, i) => `${(i * step).toFixed(1)},${y(v)}`).join(' '),
    refY: ceil > 0 ? Number(y(ceil)) : null,
  };
}

/** Case-insensitive substring filter over log lines; a trailing newline does not count as a line. */
export function filterLines(text: string, query: string): { text: string; shown: number; total: number } {
  if (text === '') return { text: '', shown: 0, total: 0 };
  const lines = text.replace(/\n$/, '').split('\n');
  const q = query.toLowerCase();
  const kept = q ? lines.filter((line) => line.toLowerCase().includes(q)) : lines;
  return { text: kept.join('\n'), shown: kept.length, total: lines.length };
}

/** `GET /api/session`: the roles that need no password, in role order; anything else is ignored. */
export function parseOpenRoles(value: unknown): Role[] {
  const open = (value as { open?: unknown } | null)?.open;
  return Array.isArray(open) ? ROLES.filter((role) => open.includes(role)) : [];
}

/** System › Watchdog (B283): the exit bounds `watchdog.set` offers, Off first; a value set by hand in settings.json
 * that is not among them is listed too, so the menu shows what the engine uses. Values are seconds as text, 'off' = null. */
export const WATCHDOG_CHOICES = [30, 60, 120, 300];
export function watchdogChoices(current: number | null): { value: string; label: string }[] {
  const seconds = current !== null && !WATCHDOG_CHOICES.includes(current) ? [...WATCHDOG_CHOICES, current].sort((a, b) => a - b) : WATCHDOG_CHOICES;
  return [{ value: 'off', label: 'Off' }, ...seconds.map((s) => ({ value: String(s), label: s % 60 === 0 ? `${s / 60} min` : `${s} s` }))];
}
export function watchdogArg(value: string): number | null {
  return value === 'off' ? null : Number(value);
}
