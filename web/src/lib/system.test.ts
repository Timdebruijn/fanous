// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
import { describe, expect, it } from 'vitest';
import type { ReadinessItemDoc } from './docs';
import {
  ageText, blockingNote, citpIdleText, listenerLines, droppedTone, filterLines, formatClock, headerCaption, memoryText, metricTiles, outputTone, parseMetrics, parseOpenRoles, permissionRow, staleCaption,
  plural, readinessBadge, readinessSummary, resumedDetail, resumedText, sparkline, stampText, thermalTone, typedNumber, watchdogArg, watchdogChoices,
} from './system';

const item = (state: ReadinessItemDoc['state'], acknowledged = false): ReadinessItemDoc => ({ id: state, title: state, state, detail: '', fix: '', acknowledged });

describe('clocks and captions', () => {
  it('formats uptime as h:mm:ss', () => {
    expect(formatClock(0)).toBe('0:00:00');
    expect(formatClock(59.9)).toBe('0:00:59');
    expect(formatClock(3723)).toBe('1:02:03');
    expect(formatClock(100 * 3600)).toBe('100:00:00');
    expect(formatClock(-5)).toBe('0:00:00');
    expect(formatClock(Number.NaN)).toBe('0:00:00');
  });

  it('shows a check stamp in local hh:mm:ss, and never for 0', () => {
    expect(stampText(0)).toBe('never');
    expect(stampText(new Date(2026, 9, 23, 13, 5, 9).getTime() / 1000)).toBe('13:05:09');
    expect(stampText(new Date(2026, 9, 23, 0, 5, 9).getTime() / 1000)).toBe('00:05:09');
  });

  it('words the resume banner per cause: a deliberate restart or an unclean stop (B181)', () => {
    expect(resumedDetail(true)).toBe('Engine › Restart Engine kept show mode on; check the outputs.');
    expect(resumedDetail(false)).toBe('The engine stopped uncleanly during the show; check the outputs and the log.');
    expect(resumedDetail(undefined)).toBe('The engine stopped uncleanly during the show; check the outputs and the log.');
  });

  it('names the restart time when show mode resumed by itself', () => {
    expect(resumedText(null)).toBeNull();
    expect(resumedText(undefined)).toBeNull();
    expect(resumedText(0)).toBeNull();
    expect(resumedText(new Date(2026, 9, 26, 20, 7, 41).getTime() / 1000)).toBe('Show mode resumed after the engine restarted at 20:07');
    expect(resumedText(new Date(2026, 9, 26, 0, 7, 41).getTime() / 1000)).toBe('Show mode resumed after the engine restarted at 00:07');
  });

  it('leaves out header parts the engine has not published', () => {
    expect(headerCaption({ chip: 'M4 Max', os: 'macOS 27.0', version: '0.7.0', uptimeSeconds: 3723 })).toBe('M4 Max · macOS 27.0 · engine 0.7.0 · up 1:02:03');
    expect(headerCaption({ chip: '', os: '', version: '', uptimeSeconds: 0 })).toBe('up 0:00:00');
  });

  it('formats ages and memory', () => {
    expect(ageText(-1)).toBe('never');
    expect(ageText(0.04)).toBe('0.0 s');
    expect(ageText(12.34)).toBe('12.3 s');
    expect(memoryText(0.623, 64)).toBe('62 % free · 64 GB');
    expect(memoryText(2, 0)).toBe('100 % free');
  });
});

describe('listeners (B183)', () => {
  it('names a listener that is down, in yellow, and one that listens', () => {
    expect(listenerLines([{ name: 'HTTPS', error: null }, { name: 'Art-Net', error: 'Address already in use, trying again' }])).toEqual([
      { text: 'HTTPS listening', tone: '' },
      { text: 'Art-Net not listening: Address already in use, trying again', tone: 'yellow' },
    ]);
  });

  it('shows a dash when an older engine sends no list', () => {
    expect(listenerLines(undefined)).toEqual([{ text: '—', tone: '' }]);
  });

  it('says not listening for a CITP whose listener is down, not running for one that never started', () => {
    expect(citpIdleText([{ name: 'HTTPS', error: null }, { name: 'CITP', error: 'Network is down, trying again' }])).toBe('not listening');
    expect(citpIdleText([{ name: 'HTTPS', error: null }, { name: 'CITP', error: null }])).toBe('not running');
    expect(citpIdleText([{ name: 'HTTPS', error: null }])).toBe('not running');
    expect(citpIdleText(undefined)).toBe('not running');
  });
});

describe('machine tones', () => {
  it('colours thermal state: only serious and critical are red', () => {
    expect(['nominal', 'fair', 'serious', 'critical', '?'].map(thermalTone)).toEqual(['green', 'yellow', 'red', 'red', 'yellow']);
  });

  it('colours output state: lost is the only red', () => {
    expect(['bound', 'lost', 'unassigned'].map(outputTone)).toEqual(['green', 'red', 'off']);
  });
});

describe('readiness', () => {
  it('maps every item state to a dot and a word', () => {
    expect(readinessBadge(item('ok'))).toEqual({ tone: 'green', label: 'ok' });
    expect(readinessBadge(item('warn'))).toEqual({ tone: 'yellow', label: 'warning' });
    expect(readinessBadge(item('fail'))).toEqual({ tone: 'red', label: 'failed' });
    expect(readinessBadge(item('fail', true))).toEqual({ tone: 'yellow', label: 'acknowledged' });
    expect(readinessBadge(item('manual'))).toEqual({ tone: 'off', label: 'manual' });
    expect(readinessBadge(item('hard'))).toEqual({ tone: 'red', label: 'blocking' });
  });

  it('is not ready on a hard failure or an unacknowledged failure, ready once acknowledged', () => {
    expect(readinessSummary([item('ok'), item('manual')], 100).status).toBe('ready');
    expect(readinessSummary([item('ok'), item('fail')], 100)).toMatchObject({ status: 'notReady', blocking: [{ id: 'fail' }] });
    expect(readinessSummary([item('ok'), item('hard')], 100).status).toBe('notReady');
    expect(readinessSummary([item('fail', true), item('manual')], 100).status).toBe('ready');
    expect(readinessSummary([item('hard', true)], 100).status).toBe('notReady');
  });

  it('is unchecked until the first run, but a known failure still blocks', () => {
    expect(readinessSummary([], 0).status).toBe('unchecked');
    expect(readinessSummary([item('fail')], 0).status).toBe('notReady');
  });

  it('names the blocking items after "not ready" in the status bar only while show mode is on (B185)', () => {
    const blocking = readinessSummary([item('ok'), item('fail'), item('hard'), item('warn')], 100).blocking;
    expect(blockingNote(true, blocking)).toBe('fail + 1 more');
    expect(blockingNote(true, blocking.slice(1))).toBe('hard');
    expect(blockingNote(false, blocking)).toBeNull();
    expect(blockingNote(true, readinessSummary([item('fail', true)], 100).blocking)).toBeNull();
  });
});

describe('metrics', () => {
  const full = {
    frames: 60, missed: 1, late: 2, textureMisses: 3, staleFrames: 4, cpuMsP50: 1, cpuMsP99: 2.25, cpuMsMax: 3, gpuMsP50: 0.5, gpuMsP99: 4, gpuMsMax: 8,
    dmxToPhotonMsP50: 12, dmxToPhotonMsP99: 20.04, dmxSamples: 37, windowSeconds: 1, clients: 2, lagging: 1, showMode: true, uptimeSeconds: 99,
    audio: { callbacks: 100, underruns: 1, corrections: 4, maxDriftMs: 1.234 }, preview: { framesIn: 30, framesOut: 29, skipped: 1 },
  };

  it('parses the engine summary', () => {
    expect(parseMetrics(full)).toEqual(full);
  });

  it('falls back to defaults for missing, malformed or non-finite values', () => {
    const m = parseMetrics({ frames: 'x', missed: null, late: Number.POSITIVE_INFINITY, audio: 'no', preview: null, showMode: 'yes' });
    expect(m).toMatchObject({ frames: 0, missed: 0, late: 0, cpuMsMax: 0, audio: null, preview: null, showMode: false });
    expect(parseMetrics(null).frames).toBe(0);
    expect(parseMetrics('nope').preview).toBeNull();
    expect(parseMetrics({ audio: {} }).audio).toEqual({ callbacks: 0, underruns: 0, corrections: 0, maxDriftMs: 0 });
  });

  it('builds the tiles with the DMX sample count and the optional groups', () => {
    const tiles = Object.fromEntries(metricTiles(parseMetrics(full), true).map((t) => [t.id, t]));
    expect(tiles.fps!.value).toBe('60');
    expect(tiles.dropped).toMatchObject({ value: '3', tone: 'red' });
    expect(tiles.gpu!.value).toBe('0.5 / 4.0 / 8.0');
    expect(tiles.cpu!.value).toBe('1.0 / 2.3 / 3.0');
    expect(tiles.dmx).toMatchObject({ value: '12.0 / 20.0 (37)', note: 'display scan-out not included' });
    expect(tiles.clients).toMatchObject({ value: '2', tone: 'yellow' });
    expect(tiles.staleFrames).toMatchObject({ value: '4', caption: 'stale frames', tone: '' });
    expect(tiles.preview!.value).toBe('30 / 29 / 1');
    expect(tiles.audio).toMatchObject({ value: '1 / 4 / 1.2 ms', tone: 'yellow' });
  });

  // B384: one stale second is a retrigger or a seek (by design); two polls in a row with stale frames are a decoder behind
  it('makes stale frames yellow only when the poll before had some too', () => {
    const stale = (n: number) => metricTiles(parseMetrics({ ...full, staleFrames: n }), false, parseMetrics({ ...full, staleFrames: 2 })).find((t) => t.id === 'staleFrames')!;
    expect(stale(3)).toMatchObject({ value: '3', tone: 'yellow' });
    expect(stale(0).tone).toBe('');
    const after = (n: number) => metricTiles(parseMetrics({ ...full, staleFrames: 3 }), false, parseMetrics({ ...full, staleFrames: n })).find((t) => t.id === 'staleFrames')!;
    expect(after(0).tone).toBe('');
  });

  // B384: the status bar's live.metrics carries the second's stale count; older engines send none
  it('adds the stale frames of the last second to the status bar caption', () => {
    expect(staleCaption(3)).toBe(' · 3 stale');
    expect(staleCaption(0)).toBe('');
    expect(staleCaption(undefined)).toBe('');
  });

  it('normalises fps to the window and shows dashes without data or subsystems', () => {
    expect(metricTiles(parseMetrics({ frames: 30, windowSeconds: 0.5 }), false)[0]!.value).toBe('60');
    expect(metricTiles(parseMetrics({ frames: 59 }), false)[0]!.value).toBe('59');
    expect(metricTiles(null, true).every((t) => t.value === '—' && t.tone === '')).toBe(true);
    const bare = Object.fromEntries(metricTiles(parseMetrics({}), false).map((t) => [t.id, t]));
    expect(bare.dmx!.value).toBe('— (0)');
    expect(bare.preview).toMatchObject({ value: '—', caption: 'preview frames · no encoder running' });
    expect(bare.audio!.caption).toBe('audio · no mixer running');
  });

  it('flags dropped frames red only in show mode', () => {
    expect(droppedTone(0, true)).toBe('');
    expect(droppedTone(2, true)).toBe('red');
    expect(droppedTone(2, false)).toBe('yellow');
  });
});

describe('sparkline', () => {
  it('scales to the data inside 2 px of padding', () => {
    expect(sparkline([0, 5, 10], 100, 24)).toEqual({ points: '0.0,22.0 50.0,12.0 100.0,2.0', refY: null });
  });

  it('keeps a calm trace low under a ceiling and reports the ceiling line', () => {
    const { points, refY } = sparkline([2, 2], 10, 24, 10);
    expect(points).toBe('0.0,18.0 10.0,18.0');
    expect(refY).toBe(2);
    expect(sparkline([20], 10, 24, 10).refY).toBe(12);
  });

  it('draws nothing for fewer than two values and survives all zeros', () => {
    expect(sparkline([], 100, 24).points).toBe('');
    expect(sparkline([3], 100, 24).points).toBe('');
    expect(sparkline([0, 0, -1], 100, 24).points).toBe('0.0,22.0 50.0,22.0 100.0,22.0');
  });
});

describe('log filter', () => {
  const log = 'a Start\nb error: disk\nc ERROR: net\nd ok\n';

  it('passes everything without a query and ignores the trailing newline', () => {
    expect(filterLines(log, '')).toEqual({ text: 'a Start\nb error: disk\nc ERROR: net\nd ok', shown: 4, total: 4 });
  });

  it('matches case-insensitively and counts what is hidden', () => {
    expect(filterLines(log, 'error')).toEqual({ text: 'b error: disk\nc ERROR: net', shown: 2, total: 4 });
    expect(filterLines(log, 'zzz')).toEqual({ text: '', shown: 0, total: 4 });
  });

  it('handles an empty log', () => {
    expect(filterLines('', 'x')).toEqual({ text: '', shown: 0, total: 0 });
  });
});

describe('session', () => {
  it('reads the open roles in role order and ignores junk', () => {
    expect(parseOpenRoles({ role: 'monitor', open: ['programmer', 'monitor', 'root'] })).toEqual(['monitor', 'programmer']);
    expect(parseOpenRoles({ role: null, open: [] })).toEqual([]);
    expect(parseOpenRoles(null)).toEqual([]);
    expect(parseOpenRoles({ open: 'monitor' })).toEqual([]);
  });
});

describe('capture permissions (B73)', () => {
  it('screen: denied offers Authorize with the Settings-then-restart caption, granted is green', () => {
    expect(permissionRow('screen', 'denied', true)).toEqual({
      tone: 'yellow', word: 'denied', authorize: true,
      caption: 'opens System Settings › Privacy & Security › Screen & System Audio Recording: allow Fanous, then Engine › Restart Engine',
    });
    expect(permissionRow('screen', 'granted', true)).toEqual({ tone: 'green', word: 'granted', authorize: false, caption: null });
    // an engine from before B125 may still send "pending": denied, with its own word
    expect(permissionRow('screen', 'pending', true)).toMatchObject({ tone: 'yellow', word: 'pending', authorize: true });
  });
  it('camera: not asked and denied offer Authorize without a caption; an unknown state reads as denied but keeps its word', () => {
    expect(permissionRow('camera', 'notDetermined', true)).toMatchObject({ tone: 'yellow', word: 'not asked', authorize: true, caption: null });
    expect(permissionRow('camera', 'restricted', true)).toMatchObject({ tone: 'yellow', word: 'restricted', authorize: true, caption: null });
  });
  it('missing while no layer shows an input of the kind: grey, Authorize still offered (DESIGN §12.1)', () => {
    expect(permissionRow('camera', 'denied', false)).toMatchObject({ tone: 'off', word: 'denied', authorize: true });
    expect(permissionRow('screen', 'granted', false)).toMatchObject({ tone: 'green', authorize: false });
    // the microphone (LTC, B137): yellow only while timecode is on LTC with the switch on
    expect(permissionRow('microphone', 'notDetermined', true)).toEqual({ tone: 'yellow', word: 'not asked', authorize: true, caption: null });
    expect(permissionRow('microphone', 'denied', false)).toMatchObject({ tone: 'off', authorize: true });
  });
});

describe('plural', () => {
  it('puts the singular after 1 only', () => {
    expect(plural(1, 'output')).toBe('1 output');
    expect(plural(0, 'output')).toBe('0 outputs');
    expect(plural(2, 'decode error')).toBe('2 decode errors');
    expect(plural(1, 'canvas', 'canvases')).toBe('1 canvas');
    expect(plural(3, 'canvas', 'canvases')).toBe('3 canvases');
  });
});

describe('typedNumber', () => {
  it('reads a typed number; blank, not a number, infinite or below min is null', () => {
    const typed = (value: string, min?: number) => typedNumber({ value } as HTMLInputElement, min);
    expect([typed('2.5'), typed(' -3 '), typed('0', 0)]).toEqual([2.5, -3, 0]);
    expect([typed(''), typed('  '), typed('abc'), typed('1e999'), typed('-1', 0)]).toEqual([null, null, null, null, null]);
  });
});

describe('watchdog menu (B283)', () => {
  it('offers Off and the bounds watchdog.set accepts', () => {
    expect(watchdogChoices(null)).toEqual([
      { value: 'off', label: 'Off' }, { value: '30', label: '30 s' }, { value: '60', label: '1 min' }, { value: '120', label: '2 min' }, { value: '300', label: '5 min' },
    ]);
    expect(watchdogChoices(60).map((c) => c.value)).toEqual(['off', '30', '60', '120', '300']);
  });
  it('lists a value set by hand in settings.json in order', () => {
    expect(watchdogChoices(45).map((c) => c.label)).toEqual(['Off', '30 s', '45 s', '1 min', '2 min', '5 min']);
    expect(watchdogChoices(5).map((c) => c.label)).toEqual(['Off', '5 s', '30 s', '1 min', '2 min', '5 min']);
  });
  it('turns the choice into the command argument', () => {
    expect(watchdogArg('off')).toBeNull();
    expect(watchdogArg('120')).toBe(120);
  });
});
