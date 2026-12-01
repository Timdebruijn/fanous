// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
import { describe, expect, it } from 'vitest';
import vectors from '../../../Tests/Fixtures/patch-slots.json';
import type { PatchEntry, UniverseInfo, UniverseSettingsDoc } from './docs';
import {
  FALLBACK_FIXTURES, advanceUniverse, blockStart, buildCells, buildPatch, cellLabel, compareUniverse, defaultPair, fixturesText, frameValues,
  groupSlots, interfaceOptions, layEntries, moveAfterLayers, paramAt, paramName, parseUniverseName, parseChannelMap, patchTarget, rangeText, rowStatus, rowSummary,
  sheetFaults, sheetRows, sheetTSV, sheetUniverse, slotOf, standardStart, summarize, universeHealth, universeLimit, universeName, universeOptions, universeRows, universesRefusedText, universeSettings, validUniverse,
  type ChannelMap, type FixtureRow, type Group, type UniverseRow,
} from './patch-screen';

const spec = (name: string, key: string, channel: number, bits: 8 | 16 = 8) => ({ name, key, channel, bits });
const map: ChannelMap = {
  footprints: { layer: 64, master: 8, timecode: 8, output: 8, keystone: 16 },
  modes: {
    layer: [spec('Opacity', 'opacity', 1, 16), spec('Volume', 'volume', 3), spec('Scale', 'scale', 10, 16)],
    master: [spec('Dimmer', 'dimmer', 1)],
    output: [],
    keystone: [spec('Top-left X', 'topLeftX', 1, 16)],
    timecode: [],
  },
  fixtures: [...FALLBACK_FIXTURES],
};
const at = (fixture: string, universe: string, address: number): PatchEntry => ({ fixture, universe, address });
/** The fixtures alone, through the production path. */
const buildFixtures = (...args: Parameters<typeof buildPatch>) => buildPatch(...args).rows;
const live = (id: string): UniverseInfo => ({ id, active: false, packets: 0, source: '', ageSeconds: -1 });

describe('universe naming and lists', () => {
  it('shortens Art-Net and sACN ids and leaves others alone', () => {
    expect(universeName('artnet:0.0.1')).toBe('A 0.0.1');
    expect(universeName('sacn:3')).toBe('S 3');
    expect(universeName('other:7')).toBe('other:7');
  });

  it('sorts Art-Net before sACN and numerically', () => {
    const ids = ['sacn:10', 'sacn:2', 'artnet:0.0.10', 'artnet:0.0.2', 'artnet:0.1.0'];
    expect(ids.sort(compareUniverse)).toEqual(['artnet:0.0.2', 'artnet:0.0.10', 'artnet:0.1.0', 'sacn:2', 'sacn:10']);
  });

  it('builds a deduplicated, sorted option list with the standard universes', () => {
    const options = universeOptions([at('Layer 1', 'sacn:7', 1), at('Layer 2', 'artnet:0.0.1', 1)], [live('sacn:7'), live('artnet:2.0.0')]);
    expect(options).toEqual([
      'artnet:0.0.0', 'artnet:0.0.1', 'artnet:0.0.2', 'artnet:0.0.3', 'artnet:2.0.0',
      'sacn:1', 'sacn:2', 'sacn:3', 'sacn:4', 'sacn:7',
    ]);
  });

  it('reads per-universe settings, with the engine defaults for universes without an entry', () => {
    expect(universeSettings(undefined, 'artnet:0.0.0')).toEqual({
      id: 'artnet:0.0.0', protocol: 'artnet', interface: 'any', holdOnLoss: 'hold', lossTimeout: 2.5, sacnPriorityMode: 'highest', pair: 'sacn:1',
    });
    expect(universeSettings([], 'sacn:1')).toMatchObject({ protocol: 'sacn', pair: 'artnet:0.0.0' });
    const stored = { ...universeSettings(undefined, 'sacn:2'), holdOnLoss: 'zero' as const };
    expect(universeSettings([stored], 'sacn:2').holdOnLoss).toBe('zero');
  });

  it('maps pairs and parses universe names like the engine', () => {
    expect(defaultPair('artnet:0.0.0')).toBe('sacn:1');
    expect(defaultPair('artnet:1.2.3')).toBe(`sacn:${(1 << 8) + (2 << 4) + 3 + 1}`);
    expect(defaultPair('sacn:300')).toBe('artnet:1.2.11');
    expect(parseUniverseName('S 7')).toBe('sacn:7');
    expect(parseUniverseName(' a 0.0.1 ')).toBe('artnet:0.0.1');
    expect(parseUniverseName('sacn:9')).toBe('sacn:9');
    expect(parseUniverseName('x')).toBe('x');
    for (const ok of ['artnet:0.0.0', 'artnet:127.15.15', 'sacn:1', 'sacn:63999']) expect(validUniverse(ok), ok).toBe(true);
    for (const bad of ['artnet:128.0.0', 'artnet:0.16.0', 'artnet:0.0.16', 'artnet:0.0', 'sacn:0', 'sacn:64000', 'x', '']) expect(validUniverse(bad), bad).toBe(false);
  });

  it('offers every interface by name and address and marks an absent current one', () => {
    const list = [{ name: 'lo0', address: '127.0.0.1' }, { name: 'en0', address: '10.0.0.5' }];
    expect(interfaceOptions(list, 'any').map((o) => o.value)).toEqual(['any', 'lo0', '127.0.0.1', 'en0', '10.0.0.5']);
    expect(interfaceOptions(list, 'en5').at(-1)).toEqual({ value: 'en5', label: 'en5 (not present)' });
    expect(interfaceOptions(undefined, 'any')).toEqual([{ value: 'any', label: 'All interfaces' }]);
  });

  it('classifies universe health', () => {
    const base = { id: 'sacn:1', active: false, packets: 0, source: '', ageSeconds: 0 };
    expect(universeHealth({ ...base, active: true, packets: 1200, source: 'MA3' })).toEqual({ tone: 'green', text: '1200 packets · MA3' });
    expect(universeHealth({ ...base, ageSeconds: 1.26 })).toEqual({ tone: 'yellow', text: '1.3 s' });
    expect(universeHealth({ ...base, ageSeconds: 2.5 }).tone).toBe('yellow');
    expect(universeHealth({ ...base, ageSeconds: 2.6 })).toEqual({ tone: 'red', text: 'lost' });
    expect(universeHealth({ ...base, ageSeconds: 4 }, 5).tone).toBe('yellow');
    expect(universeHealth({ ...base, ageSeconds: -1 })).toEqual({ tone: 'yellow', text: 'never seen' });
    expect(universeHealth(undefined).tone).toBe('yellow');
  });

  it('says on the universe what the engine caps did in the last minute (B347)', () => {
    const base = { id: 'sacn:1', active: true, packets: 1200, source: 'MA3 (p100)', ageSeconds: 0 };
    const limits = { sourcesRefused: { count: 4985, ageSeconds: 3.4 }, sourcesReplaced: { count: 1, ageSeconds: 20 } };
    expect(universeLimit({ ...base, limits })).toEqual({
      text: 'sACN source refused',
      short: 'refused',
      title: 'sACN: 16 sources per universe; Art-Net: two senders per universe, packets of a third are ignored. Since the engine started: 4985 packets of new sACN sources refused, the last one 3 s ago; 1 sACN source replaced by a higher priority, the last one 20 s ago',
      warn: true,
    });
    // each kind by its own time: refusals an hour ago, a replacement now, reads "replaced"
    expect(universeLimit({ ...base, limits: { ...limits, sourcesRefused: { count: 4985, ageSeconds: 3600 } } })).toMatchObject({ text: 'sACN source replaced', short: 'replaced' });
    expect(universeLimit({ ...base, conflict: true, limits: { sendersIgnored: { count: 88, ageSeconds: 0 } } })).toEqual({
      text: 'packets of a third Art-Net sender ignored', short: '3rd sender',
      title: 'sACN: 16 sources per universe; Art-Net: two senders per universe, packets of a third are ignored. Since the engine started: 88 packets of a third Art-Net sender ignored, the last one 0 s ago',
      warn: true,
    });
    // two Art-Net senders (B306): for as long as both send, named from the source text, with what to do
    const two = { ...base, id: 'artnet:0.0.0', source: '10.0.0.1 (10.0.0.2 standby)', conflict: true };
    expect(universeLimit(two)).toEqual({
      text: 'two Art-Net senders: 10.0.0.1 in control, 10.0.0.2 standby', short: '2 senders',
      title: 'Planned main and backup. If not meant: stop one console, send AcCancelMerge from the one that should be in control, or use sACN with priorities (Art-Net has no priority)',
      warn: false,
    });
    // the owner's decision of 2026-12-01: two senders are no warning: green, with the text that names them
    expect(universeHealth(two)).toEqual({ tone: 'green', text: 'two Art-Net senders: 10.0.0.1 in control, 10.0.0.2 standby', title: universeLimit(two)!.title });
    expect(universeHealth({ ...two, limits: { sendersIgnored: { count: 3, ageSeconds: 1 } } }).tone).toBe('yellow');  // a third: yellow
    expect(universeHealth({ ...two, active: false, ageSeconds: 2.6 })).toEqual({ tone: 'red', text: 'lost' });
    expect(universeLimit({ ...two, source: 'odd' })?.text).toBe('two Art-Net senders: one in control, one standby');
    expect(universeLimit({ ...two, conflict: false })).toBeNull();
    // an old third-sender count does not hide the two senders that still send
    expect(universeLimit({ ...two, limits: { sendersIgnored: { count: 9, ageSeconds: 300 } } })?.short).toBe('2 senders');
    expect(universeLimit({ ...base, limits: { sourcesRefused: { count: 1, ageSeconds: 61 } } })).toBeNull();
    expect(universeLimit(base)).toBeNull();
    // receiving, but a console was refused: yellow with the refusal; a lost universe stays red
    expect(universeHealth({ ...base, limits })).toMatchObject({ tone: 'yellow', text: 'sACN source refused' });
    expect(universeHealth({ ...base, active: false, ageSeconds: 2.6, limits })).toEqual({ tone: 'red', text: 'lost' });
    expect(universesRefusedText({ packets: 5300, ageSeconds: 12.2 })).toBe('256-universe limit: 5300 packets of unpatched universes refused since the engine started, the last one 12 s ago');
    expect(universesRefusedText({ packets: 5300, ageSeconds: 60.5 })).toBeNull();
    expect(universesRefusedText(undefined)).toBeNull();
    const [row] = universeRows(buildFixtures([at('Layer 1', 'artnet:0.0.0', 1)], 1, null), [{ id: 'artnet:0.0.0', active: true, packets: 9, source: 'desk', ageSeconds: 0, limits }], []);
    expect(row).toMatchObject({ state: 'sACN source refused', health: { tone: 'yellow', text: 'sACN source refused' } });
  });
});

describe('buildFixtures', () => {
  it('lists layers (patched or not), Master, then outputs 1–8 in numeric order, each with its Keystone', () => {
    const rows = buildFixtures([at('Output 8', 'sacn:1', 100), at('Layer 2', 'artnet:0.0.0', 65), at('Output 2', 'sacn:1', 200)], 3, map, [8, 10, 2]);
    expect(rows.map((r) => r.name)).toEqual(['Layer 1', 'Layer 2', 'Layer 3', 'Master', 'Timecode', 'Output 2', 'Keystone 2', 'Output 8', 'Keystone 8']);
    expect(rows[7]).toMatchObject({ kind: 'output', number: 8, optional: false, patched: true });
    expect(buildFixtures([], 40, null).filter((r) => r.kind === 'layer')).toHaveLength(32); // layers above 32 never render
    expect(rows[6]).toMatchObject({ type: 'keystone', typeLabel: 'Keystone', footprint: 16, patched: false });
    const keystone = buildFixtures([at('Keystone 3', 'sacn:1', 9)], 0, null, [3]);
    expect(keystone.map((r) => [r.name, r.footprint, r.end])).toEqual([['Master', 8, 0], ['Timecode', 8, 0], ['Output 3', 8, 0], ['Keystone 3', 16, 24]]);
    expect(paramAt(map, 'keystone', 2)).toMatchObject({ spec: { key: 'topLeftX' }, fine: true });
    expect(rows[0]).toMatchObject({ patched: false, address: 0, end: 0 });
    expect(rows[1]).toMatchObject({ patched: true, address: 65, end: 128, footprint: 64, typeLabel: 'Layer' });
    expect(rangeText(rows[1]!)).toBe('65–128');
    expect(rangeText(rows[0]!)).toBe('—');
  });

  it('falls back to 64/8/8 without a channel map and ignores layers above layerCount', () => {
    const rows = buildFixtures([at('Layer 1', 'artnet:0.0.0', 1), at('Master', 'artnet:0.0.0', 65), at('Layer 9', 'artnet:0.0.0', 1)], 2, null);
    expect(rows.map((r) => [r.name, r.footprint])).toEqual([['Layer 1', 64], ['Layer 2', 64], ['Master', 8], ['Timecode', 8]]);
    expect(rows.every((r) => r.collisions.length === 0)).toBe(true);
    expect(buildFixtures([], 0, null).map((r) => r.name)).toEqual(['Master', 'Timecode']);
  });

  it('lists every output, patched or not, and no Output fixture without its output', () => {
    const rows = buildFixtures([at('Output 1', 'artnet:0.0.1', 9), at('Output 4', 'artnet:0.0.1', 33)], 0, map, [1, 5]);
    expect(rows.map((r) => [r.name, r.patched])).toEqual([['Master', false], ['Timecode', false], ['Output 1', true], ['Keystone 1', false], ['Output 5', false], ['Keystone 5', false]]);
  });

  it('treats address 0 as unpatched', () => {
    const [row] = buildFixtures([at('Layer 1', 'artnet:0.0.0', 0)], 1, map);
    expect(row).toMatchObject({ patched: false, universe: 'artnet:0.0.0', address: 0 });
    expect(rowStatus(row!, 'dmx')).toEqual({ tone: 'warn', text: 'no address · stays dark' });
  });

  it('finds collisions per universe with the contested range, and none for touching ranges', () => {
    const rows = buildFixtures(
      [at('Layer 1', 'artnet:0.0.0', 1), at('Layer 2', 'artnet:0.0.0', 40), at('Layer 3', 'artnet:0.0.0', 104), at('Layer 4', 'sacn:1', 1)],
      4, map);
    expect(rows[0]!.collisions).toEqual([{ with: 'Layer 2', from: 40, to: 64 }]);
    expect(rows[1]!.collisions).toEqual([{ with: 'Layer 1', from: 40, to: 64 }]); // Layer 2 ends at 103, Layer 3 starts at 104
    expect(rows[2]!.collisions).toEqual([]);
    expect(rows[3]!.collisions).toEqual([]); // same address, other universe
    expect(rowStatus(rows[0]!, 'dmx')).toEqual({ tone: 'bad', text: 'collides with Layer 2 · 40–64' });
    expect(rowStatus(rows[2]!, 'dmx')).toEqual({ tone: 'ok', text: 'ok' });
    expect(summarize(rows)).toEqual({ fixtures: 6, universes: 2, collisions: 1 });
  });

  it('counts every colliding pair and mentions the extra ones', () => {
    const rows = buildFixtures([at('Layer 1', 'sacn:1', 1), at('Layer 2', 'sacn:1', 1), at('Master', 'sacn:1', 60)], 2, map);
    expect(summarize(rows).collisions).toBe(3);
    expect(rowStatus(rows[0]!, 'dmx').text).toBe('collides with Layer 2 · 1–64 (+1)');
  });

  it('flags a range past channel 512 and clips its collisions at 512', () => {
    const rows = buildFixtures([at('Layer 1', 'artnet:0.0.0', 500), at('Master', 'artnet:0.0.0', 505)], 1, map);
    expect(rows[0]).toMatchObject({ end: 563, exceeds: true });
    expect(rows[1]).toMatchObject({ end: 512, exceeds: false });
    expect(rows[0]!.collisions).toEqual([{ with: 'Master', from: 505, to: 512 }]);
    expect(rowStatus(rows[0]!, 'dmx').text).toBe('collides with Master · 505–512; exceeds universe');
    const [alone] = buildFixtures([at('Layer 1', 'artnet:0.0.0', 449)], 1, map);
    expect(alone!.exceeds).toBe(false); // 449 + 64 - 1 = 512
    expect(rowStatus(buildFixtures([at('Layer 1', 'artnet:0.0.0', 450)], 1, map)[0]!, 'dmx')).toEqual({ tone: 'bad', text: 'exceeds universe' });
  });
});

describe('paramAt', () => {
  it('finds coarse, fine and plain channels and gaps', () => {
    expect(paramAt(map, 'layer', 1)).toMatchObject({ spec: { key: 'opacity' }, fine: false });
    expect(paramAt(map, 'layer', 2)).toMatchObject({ spec: { key: 'opacity' }, fine: true });
    expect(paramAt(map, 'layer', 3)).toMatchObject({ spec: { key: 'volume' }, fine: false });
    expect(paramAt(map, 'layer', 4)).toBeNull();
    expect(paramAt(map, 'layer', 11)).toMatchObject({ spec: { key: 'scale' }, fine: true });
    expect(paramAt(map, 'output', 1)).toBeNull();
    expect(paramAt(null, 'layer', 1)).toBeNull();
  });
});

describe('buildCells', () => {
  const rows = buildFixtures([at('Layer 1', 'artnet:0.0.0', 1), at('Master', 'artnet:0.0.0', 60), at('Layer 2', 'sacn:1', 449)], 2, map);

  it('always yields 512 cells and none for no universe', () => {
    expect(buildCells(rows, 'artnet:0.0.0', map)).toHaveLength(512);
    expect(buildCells(rows, null, map).every((c) => !c.owner)).toBe(true);
  });

  it('assigns owners, relative channels, parameters and collisions', () => {
    const cells = buildCells(rows, 'artnet:0.0.0', map);
    expect(cells[0]).toMatchObject({ ch: 1, owners: ['Layer 1'], rel: 1, collision: false });
    expect(paramName(cells[0]!)).toBe('Opacity');
    expect(paramName(cells[1]!)).toBe('Opacity (fine)');
    expect(cellLabel(cells[1]!)).toBe('Channel 2 · Layer 1 · Opacity (fine)');
    expect(cellLabel(cells[3]!)).toBe('Channel 4 · Layer 1 · ch 4'); // gap in the map
    expect(cells[59]).toMatchObject({ ch: 60, owners: ['Layer 1', 'Master'], collision: true, rel: 60 });
    expect(cellLabel(cells[59]!)).toBe('Channel 60 · collision · Layer 1, Master');
    expect(cells[64]).toMatchObject({ ch: 65, owners: ['Master'], rel: 6 }); // Master 60..67
    expect(cells[67]!.owner).toBeNull();
    expect(cellLabel(cells[67]!)).toBe('Channel 68 · free');
    // 64 (Layer 1) + 8 (Master) channels, 5 of them (60..64) claimed twice
    expect(cells.filter((c) => c.owner).length).toBe(64 + 8 - 5);
    expect(cells.filter((c) => c.collision).map((c) => c.ch)).toEqual([60, 61, 62, 63, 64]);
  });

  it('only shows the fixtures of the requested universe and clips at 512', () => {
    const cells = buildCells(rows, 'sacn:1', map);
    expect(cells.filter((c) => c.owner).length).toBe(64); // 449..512
    expect(cells[511]).toMatchObject({ ch: 512, owners: ['Layer 2'], rel: 64 });
    expect(cells[448]!.rel).toBe(1);
    expect(buildCells(rows, 'sacn:2', map).every((c) => !c.owner)).toBe(true);
    const past = buildFixtures([at('Layer 1', 'sacn:1', 500)], 1, map);
    expect(buildCells(past, 'sacn:1', map).filter((c) => c.owner)).toHaveLength(13);
  });
});

describe('frames and channel map', () => {
  it('pads and cuts monitor frames to 512 slots', () => {
    const exact = new Uint8Array(512).fill(7);
    expect(frameValues(exact)).toBe(exact);
    const short = frameValues(Uint8Array.of(1, 2, 3));
    expect(short).toHaveLength(512);
    expect([...short.subarray(0, 4)]).toEqual([1, 2, 3, 0]);
    expect(frameValues(new Uint8Array(600).fill(9))).toHaveLength(512);
  });

  it('accepts the engine document and rejects other shapes', () => {
    expect(parseChannelMap(map)).toBe(map);
    expect(parseChannelMap(null)).toBeNull();
    expect(parseChannelMap({ footprints: { layer: 64 }, modes: {} })).toBeNull();
    expect(parseChannelMap({ footprints: map.footprints, modes: { layer: [], master: [] } })).toBeNull();
    // `fixtures` must list every mode of `footprints`, and every listed mode needs a footprint
    expect(parseChannelMap({ footprints: map.footprints, modes: map.modes })).toBeNull();
    expect(parseChannelMap({ ...map, fixtures: map.fixtures.slice(0, 3) })).toBeNull();
    expect(parseChannelMap({ ...map, fixtures: [...map.fixtures, { mode: 'serial', name: 'Serial', per: 'serial', optional: false }] })).toBeNull();
    expect(parseChannelMap({ ...map, fixtures: [{ ...map.fixtures[0], per: undefined }, ...map.fixtures.slice(1)] })).toBeNull();
  });
});

describe('blocks', () => {
  type Vector = { universe: string; address: number };

  it('reads the shared slot vectors (Tests/Fixtures/patch-slots.json, the same file as the Swift tests)', () => {
    for (const v of vectors.slots) {
      expect(v.numbers.map((n) => slotOf(n, v.start, v.footprint)), v.name).toEqual(v.expected);
    }
    for (const v of vectors.blocks) {
      const placed = new Map(v.placed.map((p) => [p.number, { universe: p.universe, address: p.address }] as const));
      expect(blockStart(placed, v.footprint), v.name).toEqual(v.start as Vector | null);
    }
  });

  it('counts universes on like the engine: the Art-Net carry and sACN', () => {
    expect(advanceUniverse('artnet:0.0.15', 1)).toBe('artnet:0.1.0');
    expect(advanceUniverse('artnet:0.15.15', 1)).toBe('artnet:1.0.0');
    expect(advanceUniverse('artnet:127.15.15', 1)).toBeNull();
    expect(advanceUniverse('sacn:9', 2)).toBe('sacn:11');
    expect(advanceUniverse('sacn:63999', 1)).toBeNull();
    expect(advanceUniverse('other:1', 1)).toBeNull();
  });

  const layers = (n: number, universe: string, address: number, skip: number[] = []) =>
    Array.from({ length: n }, (_, i) => i + 1).filter((k) => !skip.includes(k)).map((k) => {
      const slot = slotOf(k, { universe, address }, 64)!;
      return at(`Layer ${k}`, slot.universe, slot.address);
    });
  const standard = [...layers(8, 'artnet:0.0.0', 1), at('Master', 'artnet:0.0.1', 1), at('Output 1', 'artnet:0.0.1', 9), at('Output 2', 'artnet:0.0.1', 17)];
  const group = (groups: Group[], kind: string) => groups.find((g) => g.kind === kind)!;

  it('finds each group of the standard patch as a block from its anchor', () => {
    const { groups } = buildPatch(standard, 8, map, [1, 2]);
    expect(groups.map((g) => [g.title, g.block.start, g.block.unplaced])).toEqual([
      ['Layers', { universe: 'artnet:0.0.0', address: 1 }, 0],
      ['Master', { universe: 'artnet:0.0.1', address: 1 }, 0],
      ['Outputs', { universe: 'artnet:0.0.1', address: 9 }, 0], // the Keystones are optional: not unplaced
    ]);
    expect(group(groups, 'output').rows.map((r) => r.name)).toEqual(['Output 1', 'Keystone 1', 'Output 2', 'Keystone 2']);
  });

  it('keeps a block with an unplaced fixture, and the anchor is the lowest patched number', () => {
    const g = group(buildPatch(layers(8, 'artnet:0.0.4', 1, [1, 4]), 8, map).groups, 'layer');
    expect(g.block).toMatchObject({ start: { universe: 'artnet:0.0.4', address: 1 }, required: 8, unplaced: 2, off: 0 });
  });

  it('calls a group Custom when a fixture is off its slot, and re-lays it from the anchor', () => {
    const patch = [...layers(8, 'artnet:0.0.0', 1, [3]), at('Layer 3', 'artnet:0.0.0', 300)];
    const g = group(buildPatch(patch, 8, map).groups, 'layer');
    expect(g.block).toMatchObject({ start: null, anchor: { universe: 'artnet:0.0.0', address: 1 }, required: 8, off: 1, handPlaced: 1 });
    const entries = layEntries(g, g.block.anchor!).entries;
    expect(entries).toHaveLength(8);
    expect(entries[2]).toEqual(at('Layer 3', 'artnet:0.0.0', 129));
    // a layer on another universe
    expect(group(buildPatch([...layers(8, 'artnet:0.0.0', 1, [2]), at('Layer 2', 'sacn:3', 65)], 8, map).groups, 'layer').block.off).toBe(1);
  });

  it('calls a group Custom when its start falls below 1, never rolling back across a universe', () => {
    const g = group(buildPatch([at('Layer 9', 'artnet:0.0.1', 1)], 9, map).groups, 'layer');
    expect(g.block).toMatchObject({ start: null, anchor: { universe: 'artnet:0.0.1', address: 1 }, required: 9, unplaced: 8, off: 1 });
    expect(layEntries(g, g.block.anchor!).entries.at(-1)).toEqual(at('Layer 9', 'artnet:0.0.2', 1));
  });

  it('lays a block across the Art-Net carry, sACN and the 512 boundary', () => {
    const carry = group(buildPatch(layers(16, 'artnet:0.0.15', 1), 16, map).groups, 'layer');
    expect(carry.block.start).toEqual({ universe: 'artnet:0.0.15', address: 1 });
    expect(layEntries(carry, carry.block.start!).entries[8]).toEqual(at('Layer 9', 'artnet:0.1.0', 1));
    expect(group(buildPatch(layers(9, 'sacn:1', 1), 9, map).groups, 'layer').block.start).toEqual({ universe: 'sacn:1', address: 1 });
    const boundary = group(buildPatch([], 8, map).groups, 'layer');
    expect(layEntries(boundary, { universe: 'artnet:0.0.4', address: 129 }).entries.slice(5, 7)).toEqual([at('Layer 6', 'artnet:0.0.4', 449), at('Layer 7', 'artnet:0.0.5', 1)]);
  });

  it('keeps an output gap: Output 3 stays on its slot after Output 2 is removed', () => {
    const g = group(buildPatch([at('Master', 'artnet:0.0.1', 1), at('Output 1', 'artnet:0.0.1', 9), at('Output 3', 'artnet:0.0.1', 25)], 8, map, [1, 3]).groups, 'output');
    expect(g.block.start).toEqual({ universe: 'artnet:0.0.1', address: 9 });
  });

  it('puts the Keystones after a ninth output, carrying at 512, and patches one on its slot or the first free range after it', () => {
    const slots = (g: Group, universe: string, address: number) => [...groupSlots(g, { universe, address })].filter(([name]) => name.startsWith('Keystone'));
    const outputs = (patch: PatchEntry[]) => group(buildPatch(patch, 8, map, [1, 2, 8]).groups, 'output');
    expect(slots(outputs(standard), 'artnet:0.0.1', 9).map(([, s]) => s!.address)).toEqual([73, 89, 185]);
    expect(slots(outputs(standard), 'artnet:0.0.1', 457).map(([, s]) => s)).toEqual([
      { universe: 'artnet:0.0.2', address: 9 }, { universe: 'artnet:0.0.2', address: 25 }, { universe: 'artnet:0.0.2', address: 121 },
    ]);
    const { rows, groups } = buildPatch([...standard, at('Layer 9', 'artnet:0.0.1', 90)], 9, map, [1, 2]);
    const g = group(groups, 'output');
    const keystone = (n: number) => rows.find((r) => r.name === `Keystone ${n}`)!;
    expect(patchTarget(g, keystone(1), rows)).toEqual({ universe: 'artnet:0.0.1', address: 73 });
    expect(patchTarget(g, keystone(2), rows)).toEqual({ universe: 'artnet:0.0.1', address: 154 }); // 89–104 meets Layer 9 at 90–153
    // all taken after it, or no Outputs block: placed by hand
    const full = buildPatch([...standard, at('Layer 9', 'artnet:0.0.1', 90), at('Layer 10', 'artnet:0.0.1', 154), at('Layer 11', 'artnet:0.0.1', 218), at('Layer 12', 'artnet:0.0.1', 282), at('Layer 13', 'artnet:0.0.1', 346), at('Layer 14', 'artnet:0.0.1', 410), at('Layer 15', 'artnet:0.0.1', 474)], 15, map, [1, 2]);
    expect(patchTarget(group(full.groups, 'output'), full.rows.find((r) => r.name === 'Keystone 2')!, full.rows)).toBeNull();
    const loose = buildPatch([at('Master', 'artnet:0.0.1', 1)], 8, map, [1]);
    expect(patchTarget(group(loose.groups, 'output'), loose.rows.find((r) => r.name === 'Keystone 1')!, loose.rows)).toBeNull();
  });

  it('moves the patched Keystones with their Outputs block and leaves the others unpatched', () => {
    const g = group(buildPatch([...standard, at('Keystone 2', 'artnet:0.0.1', 89)], 8, map, [1, 2]).groups, 'output');
    expect(layEntries(g, { universe: 'artnet:0.0.2', address: 1 }).entries).toEqual([
      at('Output 1', 'artnet:0.0.2', 1), at('Output 2', 'artnet:0.0.2', 9), at('Keystone 2', 'artnet:0.0.2', 81),
    ]);
  });

  it('patches a group as a block at the standard position, after the groups before it', () => {
    const starts = (patch: PatchEntry[], count: number) => {
      const { groups } = buildPatch(patch, count, map, [1]);
      return groups.map((_, i) => standardStart(groups, i));
    };
    expect(starts([], 8)).toEqual([{ universe: 'artnet:0.0.0', address: 1 }, { universe: 'artnet:0.0.1', address: 1 }, { universe: 'artnet:0.0.1', address: 9 }]);
    expect(starts([], 9)[1]).toEqual({ universe: 'artnet:0.0.2', address: 1 });
    expect(starts(layers(8, 'artnet:0.0.4', 1), 8)[1]).toEqual({ universe: 'artnet:0.0.5', address: 1 });
    expect(starts([at('Master', 'sacn:5', 100)], 8)[2]).toEqual({ universe: 'sacn:5', address: 108 });
  });

  it('names what took a new layer\'s slot, and moves the Master and outputs after the layers in one step', () => {
    const patch = [...standard, at('Keystone 2', 'artnet:0.0.1', 89)];
    const { rows, groups } = buildPatch(patch, 9, map, [1, 2]);
    const layer9 = rows.find((r) => r.name === 'Layer 9')!;
    expect(layer9.blocked?.slot).toEqual({ universe: 'artnet:0.0.1', address: 1 });
    expect(layer9.blocked?.by.map((r) => r.name)).toEqual(['Master', 'Output 1', 'Output 2']);
    expect(rowStatus(layer9, 'internal')).toEqual({ tone: 'warn', text: 'no address · A 0.0.1 1–64 is taken by Master, Outputs 1–2' });
    expect(moveAfterLayers(groups)).toEqual([
      at('Layer 9', 'artnet:0.0.1', 1),
      at('Master', 'artnet:0.0.2', 1),
      at('Output 1', 'artnet:0.0.2', 9), at('Output 2', 'artnet:0.0.2', 17), at('Keystone 2', 'artnet:0.0.2', 89),
    ]);
    // every output in the way is named, Keystone 2 at 89 is past the layer's 64 channels
    const seven = buildPatch([...patch, ...[3, 4, 5, 6, 7].map((n) => at(`Output ${n}`, 'artnet:0.0.1', 1 + 8 * n))], 9, map, [1, 2, 3, 4, 5, 6, 7]);
    expect(rowStatus(seven.rows.find((r) => r.name === 'Layer 9')!, 'internal').text).toBe('no address · A 0.0.1 1–64 is taken by Master, Outputs 1–7');
    // a Keystone placed by hand is in the way too, while its outputs have no block: the move would lay Layer 9 on
    // it, so it is not offered; with the outputs patched the Keystone moves along with them
    const lone = buildPatch([...standard.slice(0, 9), at('Keystone 2', 'artnet:0.0.1', 40)], 9, map, [1, 2]);
    expect(rowStatus(lone.rows.find((r) => r.name === 'Layer 9')!, 'internal').text).toBe('no address · A 0.0.1 1–64 is taken by Master, Keystone 2');
    expect(moveAfterLayers(lone.groups)).toBeNull();
    const along = buildPatch([...standard, at('Keystone 2', 'artnet:0.0.1', 40)], 9, map, [1, 2]);
    expect(moveAfterLayers(along.groups)).toEqual([
      at('Layer 9', 'artnet:0.0.1', 1),
      at('Master', 'artnet:0.0.2', 1),
      at('Output 1', 'artnet:0.0.2', 9), at('Output 2', 'artnet:0.0.2', 17), at('Keystone 2', 'artnet:0.0.2', 89),
    ]);
    // nothing blocked: not offered
    expect(moveAfterLayers(buildPatch(standard, 8, map, [1, 2]).groups)).toBeNull();
  });

  it('groups a made-up mode of an existing kind without code, and leaves out a kind it does not know', () => {
    const extra: ChannelMap = {
      footprints: { ...map.footprints, shutter: 4, serial: 32 },
      modes: { ...map.modes, shutter: [], serial: [] },
      fixtures: [...map.fixtures, { mode: 'shutter', name: 'Shutter', per: 'output', optional: true }, { mode: 'serial', name: 'Serial', per: 'serial', optional: false }],
    };
    expect(parseChannelMap(extra)).toBe(extra);
    const { rows, groups } = buildPatch([...standard, at('Shutter 2', 'artnet:0.0.1', 300)], 8, extra, [1, 2]);
    expect(groups.map((g) => g.title)).toEqual(['Layers', 'Master', 'Outputs']);
    const outputs = group(groups, 'output');
    expect(outputs.rows.map((r) => r.name)).toEqual(['Output 1', 'Keystone 1', 'Shutter 1', 'Output 2', 'Keystone 2', 'Shutter 2']);
    expect(rows.find((r) => r.name === 'Shutter 2')).toMatchObject({ typeLabel: 'Shutter', footprint: 4, optional: true, end: 303 });
    // its block follows the Keystones' (from where a ninth Keystone would sit: 73 + 8 × 16)
    expect(groupSlots(outputs, outputs.block.start!).get('Shutter 2')).toEqual({ universe: 'artnet:0.0.1', address: 205 });
    expect(rowStatus(rows.find((r) => r.name === 'Shutter 1')!, 'dmx')).toEqual({ tone: 'faint', text: 'not used' });
  });

  it('ignores a stale entry of a layer above the count: no collision, no effect on the block', () => {
    const { rows, groups } = buildPatch([...standard, at('Layer 12', 'artnet:0.0.0', 1)], 8, map, [1, 2]);
    expect(rows.some((r) => r.name === 'Layer 12')).toBe(false);
    expect(rows.every((r) => r.collisions.length === 0)).toBe(true);
    expect(group(groups, 'layer').block).toMatchObject({ start: { universe: 'artnet:0.0.0', address: 1 }, required: 8, unplaced: 0, off: 0 });
  });

  it('gives the Timecode fixture no slot in the standard layout, and Patch next to it the first free channels after the Master', () => {
    const { groups, rows } = buildPatch(standard, 8, map, [1, 2]);
    const machine = group(groups, 'machine');
    expect(machine.rows.map((r) => r.name)).toEqual(['Master', 'Timecode']);
    expect(groupSlots(machine, { universe: 'artnet:0.0.1', address: 1 }).has('Timecode')).toBe(false);
    expect(standardStart(groups, 2)).toEqual({ universe: 'artnet:0.0.1', address: 9 }); // the outputs stay where Patch.standard puts them
    const timecode = machine.rows.find((r) => r.name === 'Timecode')!;
    expect(patchTarget(machine, timecode, rows)).toEqual({ universe: 'artnet:0.0.1', address: 25 }); // after Master 1–8 and Outputs 1–2 at 9–24
    expect(layEntries(machine, { universe: 'artnet:0.0.1', address: 1 }).entries.map((e) => e.fixture)).toEqual(['Master']);
  });

  it('handles a project without outputs', () => {
    const { groups } = buildPatch(standard.slice(0, 9), 8, map, []);
    const outputs = group(groups, 'output');
    expect(outputs.rows).toEqual([]);
    expect(outputs.block).toMatchObject({ start: null, anchor: null, required: 0, unplaced: 0 });
    expect(standardStart(groups, 2)).toEqual({ universe: 'artnet:0.0.1', address: 9 });
    expect(layEntries(outputs, { universe: 'artnet:0.0.1', address: 9 })).toEqual({ entries: [], past: [] });
    // Layer 9 blocked by the Master alone: the Master moves, the outputs group has nothing to move
    expect(moveAfterLayers(buildPatch(standard.slice(0, 9), 9, map, []).groups)).toEqual([at('Layer 9', 'artnet:0.0.1', 1), at('Master', 'artnet:0.0.2', 1)]);
  });

  it('offers no Move Master and outputs while the layers are Custom, and marks the hand-placed fixtures', () => {
    const patch = [...standard.filter((e) => e.fixture !== 'Layer 3'), at('Layer 3', 'artnet:0.0.0', 300)];
    const { rows, groups } = buildPatch(patch, 9, map, [1, 2]);
    expect(group(groups, 'layer').block.start).toBeNull();
    expect(moveAfterLayers(groups)).toBeNull();
    const layer3 = rows.find((r) => r.name === 'Layer 3')!;
    expect([layer3.offBlock, rows.find((r) => r.name === 'Layer 2')!.offBlock]).toEqual([true, false]);
    expect(rowSummary(layer3, 'dmx')).toMatch(/^Layer 3, A 0\.0\.0 300–363, collides with .+, off the block$/);
  });

  it('refuses a block that would run past the last universe instead of unpatching what does not fit', () => {
    const g = group(buildPatch([], 32, map).groups, 'layer');
    const laid = layEntries(g, { universe: 'artnet:127.15.15', address: 1 });
    expect(laid.entries).toHaveLength(8);
    expect(laid.past.map((r) => r.name)).toEqual(Array.from({ length: 24 }, (_, i) => `Layer ${i + 9}`));
    expect(layEntries(g, { universe: 'sacn:63998', address: 1 }).past).toHaveLength(16);
  });

  it('says what a fixture without an address does, per Who controls and per kind', () => {
    const { rows } = buildPatch([], 1, map, [1]);
    const words = (policy: string) => rows.map((r: FixtureRow) => `${r.name}: ${rowStatus(r, policy).tone} ${rowStatus(r, policy).text}`);
    expect(words('dmx')).toEqual([
      'Layer 1: warn no address · stays dark', 'Master: faint no address · at defaults', 'Timecode: faint not used', 'Output 1: faint no address · at defaults', 'Keystone 1: faint not used',
    ]);
    for (const policy of ['internal', 'ltp', 'htp']) {
      expect(words(policy)).toEqual([
        'Layer 1: faint no address · Fanous only', 'Master: faint no address · Fanous only', 'Timecode: faint not used', 'Output 1: faint no address · Fanous only', 'Keystone 1: faint not used',
      ]);
    }
  });

  describe('patch sheet', () => {
    const sheet = (patch: PatchEntry[], layerCount: number, outputs: number[] = [], fromOne = false) => sheetRows(buildPatch(patch, layerCount, map, outputs).groups, fromOne);
    const layer = ['Fanous', 'Layer (64ch)'];

    it('gives a block on one universe one line, with the GDTF mode names, and leaves out fixtures without an address', () => {
      expect(sheet([...standard, at('Keystone 2', 'artnet:0.0.1', 89)], 8, [1, 2])).toEqual([
        ['Layers 1–8', ...layer, '8', 'A 0.0.0 = universe 0', '1, 65, 129, 193, 257, 321, 385, 449'],
        ['Master', 'Fanous', 'Master (8ch)', '1', 'A 0.0.1 = universe 1', '1'],
        ['Outputs 1–2', 'Fanous', 'Output (8ch)', '2', 'A 0.0.1 = universe 1', '9, 17'],
        ['Keystone 2', 'Fanous', 'Keystone (16ch)', '1', 'A 0.0.1 = universe 1', '89'],
      ]);
      expect(sheet([], 8)).toEqual([]);
    });

    it('gives a block that carries past 512 a line per universe, an unplaced fixture left out', () => {
      expect(sheet(layers(16, 'artnet:0.0.0', 1, [5]), 16)).toEqual([
        ['Layers 1–4, 6–8', ...layer, '7', 'A 0.0.0 = universe 0', '1, 65, 129, 193, 321, 385, 449'],
        ['Layers 9–16', ...layer, '8', 'A 0.0.1 = universe 1', '1, 65, 129, 193, 257, 321, 385, 449'],
      ]);
    });

    it('gives each fixture of a Custom group its own line', () => {
      const rows = sheet([...layers(8, 'artnet:0.0.0', 1, [3]), at('Layer 3', 'artnet:0.0.0', 300)], 8);
      expect(rows.map((cells) => `${cells[0]} ${cells[3]}× ${cells[5]}`)).toEqual(['Layer 1 1× 1', 'Layer 2 1× 65', 'Layer 3 1× 300', 'Layer 4 1× 193', 'Layer 5 1× 257', 'Layer 6 1× 321', 'Layer 7 1× 385', 'Layer 8 1× 449']);
    });

    it('counts Art-Net universes from 1 when asked, and leaves sACN numbers alone', () => {
      expect([false, true].map((fromOne) => sheetUniverse('artnet:0.0.1', fromOne))).toEqual(['A 0.0.1 = universe 1', 'A 0.0.1 = universe 2']);
      expect(sheetUniverse('artnet:0.1.0', false)).toBe('A 0.1.0 = universe 16');
      expect(sheetUniverse('artnet:1.0.0', true)).toBe('A 1.0.0 = universe 257');
      for (const fromOne of [false, true]) {
        expect(sheet(layers(9, 'sacn:1', 1), 9, [], fromOne)).toEqual([
          ['Layers 1–8', ...layer, '8', 'S 1', '1, 65, 129, 193, 257, 321, 385, 449'],
          ['Layer 9', ...layer, '1', 'S 2', '1'],
        ]);
      }
      expect(sheet(standard, 8, [1, 2], true).map((cells) => cells[4])).toEqual(['A 0.0.0 = universe 1', 'A 0.0.1 = universe 2', 'A 0.0.1 = universe 2']);
    });

    it('names the universe the console sends to when a universe receives the other protocol, or both', () => {
      const receives = (protocol: UniverseSettingsDoc['protocol']) => [{ ...universeSettings([], 'artnet:0.0.0'), protocol }];
      expect(sheetUniverse('artnet:0.0.0', false, receives('sacn'))).toBe('S 1');
      expect(sheetUniverse('artnet:0.0.0', true, receives('both'))).toBe('A 0.0.0 = universe 1 or S 1');
      expect(sheetUniverse('sacn:2', true, [{ ...universeSettings([], 'sacn:2'), protocol: 'artnet' }])).toBe('A 0.0.1 = universe 2');
      expect(sheetRows(buildPatch(standard, 8, map).groups, false, receives('sacn')).map((cells) => cells[4])).toEqual(['S 1', 'A 0.0.1 = universe 1']);
    });

    it('gives a Block one line per universe even when its optional fixtures are placed by hand', () => {
      const patch = [...standard, at('Keystone 1', 'artnet:0.0.1', 200), at('Keystone 2', 'artnet:0.0.2', 1), at('Keystone 3', 'artnet:0.0.1', 300)];
      expect(sheet(patch, 8, [1, 2, 3]).filter((cells) => cells[2] === 'Keystone (16ch)').map((cells) => `${cells[0]} ${cells[4]} ${cells[5]}`)).toEqual([
        'Keystones 1, 3 A 0.0.1 = universe 1 200, 300',
        'Keystone 2 A 0.0.2 = universe 2 1',
      ]);
    });

    it('counts the fixtures on the sheet that collide or run past channel 512', () => {
      expect(sheetFaults(buildPatch(standard, 8, map).groups)).toBe(0);
      expect(sheetFaults(buildPatch([...layers(8, 'artnet:0.0.0', 1, [3]), at('Layer 3', 'artnet:0.0.0', 300)], 8, map).groups)).toBe(3);
      expect(sheetFaults(buildPatch([at('Layer 1', 'artnet:0.0.0', 500)], 1, map).groups)).toBe(1);
    });

    it('copies as tab-separated text with a header row', () => {
      expect(sheetTSV(sheet(standard.slice(0, 9), 8))).toBe(
        'Fixtures\tFixture type\tMode\tCount\tUniverse\tAddresses\n'
        + 'Layers 1–8\tFanous\tLayer (64ch)\t8\tA 0.0.0 = universe 0\t1, 65, 129, 193, 257, 321, 385, 449\n'
        + 'Master\tFanous\tMaster (8ch)\t1\tA 0.0.1 = universe 1\t1\n',
      );
    });
  });
});

describe('universes panel', () => {
  const standard = [
    ...Array.from({ length: 8 }, (_, i) => at(`Layer ${i + 1}`, 'artnet:0.0.0', 1 + 64 * i)),
    at('Master', 'artnet:0.0.1', 1), at('Output 1', 'artnet:0.0.1', 9), at('Output 2', 'artnet:0.0.1', 17), at('Keystone 2', 'artnet:0.0.1', 89),
  ];
  const heard = (id: string, ageSeconds = 0.4): UniverseInfo => ({ ...live(id), ageSeconds, packets: 12, source: '10.0.0.5' });
  const stored = (id: string, change: Partial<UniverseSettingsDoc> = {}): UniverseSettingsDoc => ({ ...universeSettings(undefined, id), ...change });
  const texts = (out: UniverseRow[]) => out.map((u) => [universeName(u.id), u.text, u.tone]);

  it('compresses consecutive fixture numbers per type', () => {
    const rows = buildFixtures(standard, 8, null, [1, 2]);
    expect(fixturesText(rows.filter((r) => r.universe === 'artnet:0.0.0'))).toBe('Layers 1–8');
    expect(fixturesText(rows.filter((r) => r.universe === 'artnet:0.0.1' && r.patched))).toBe('Master, Outputs 1–2, Keystone 2');
    const some = buildFixtures([at('Layer 1', 'sacn:1', 1), at('Layer 2', 'sacn:1', 65), at('Layer 3', 'sacn:1', 129), at('Layer 5', 'sacn:1', 257), at('Layer 7', 'sacn:1', 385), at('Master', 'sacn:1', 449)], 8, null);
    expect(fixturesText(some.filter((r) => r.patched))).toBe('Layers 1–3, 5, 7, Master');
    expect(fixturesText([])).toBe('');
  });

  it('lists patched, heard and stored universes, sorted, with what is on each', () => {
    const out = universeRows(buildFixtures(standard, 8, null, [1, 2]), [live('artnet:0.0.0'), heard('sacn:9')], [stored('artnet:0.0.7', { holdOnLoss: 'zero', interface: 'en0' })]);
    expect(texts(out)).toEqual([
      ['A 0.0.0', 'Layers 1–8', 'ok'],
      ['A 0.0.1', 'Master, Outputs 1–2, Keystone 2', 'ok'],
      ['A 0.0.7', 'not used', 'faint'],
      ['S 9', 'heard, nothing patched', 'warn'],
    ]);
    expect(out[0]!.line).toBe('Art-Net · All interfaces · Hold last values');
    expect(out[2]!.line).toBe('Art-Net · en0 · Go to zero');
    expect(out[0]!.health).toEqual({ tone: 'yellow', text: 'never seen' });
    expect(out[3]!.health.text).toBe('0.4 s');
  });

  it('shows a patched universe with stored settings once, with those settings', () => {
    const merging = universeRows(buildFixtures(standard, 8, null), [], [stored('artnet:0.0.0', { artnetMerge: 'ltp' })]);
    expect(merging[0]!.line).toBe('Art-Net · All interfaces · Hold last values · Art-Net LTP merge');  // B502; standby says nothing
    const sacnOnly = universeRows(buildFixtures(standard, 8, null), [], [stored('artnet:0.0.0', { artnetMerge: 'ltp', protocol: 'sacn', pair: 'sacn:1' })]);
    expect(sacnOnly[0]!.line).not.toContain('merge');  // a universe fed by sACN only: the Art-Net setting does not apply
    const out = universeRows(buildFixtures(standard, 8, null), [], [stored('artnet:0.0.0', { holdOnLoss: 'internal', lossTimeout: 5 })]);
    expect(out.filter((u) => u.id === 'artnet:0.0.0').map((u) => [u.text, u.settings.holdOnLoss, u.settings.lossTimeout, u.line])).toEqual([
      ['Layers 1–8', 'internal', 5, 'Art-Net · All interfaces · UI and cues take over'],
    ]);
  });

  it('warns about a stored universe a console sends to with nothing patched', () => {
    expect(texts(universeRows([], [heard('artnet:0.0.5')], [stored('artnet:0.0.5', { holdOnLoss: 'zero' })]))).toEqual([['A 0.0.5', 'heard, nothing patched', 'warn']]);
  });

  it('names the wire universe that feeds a patched one by its pair instead of warning', () => {
    const rows = buildFixtures(standard, 8, null);
    const out = universeRows(rows, [heard('artnet:0.0.0'), heard('sacn:7')], [stored('artnet:0.0.0', { protocol: 'sacn', pair: 'sacn:7' })]);
    expect(texts(out)).toEqual([['A 0.0.0', 'Layers 1–8', 'ok'], ['A 0.0.1', 'Master', 'ok'], ['S 7', 'feeds A 0.0.0', 'ok']]);
    // Art-Net + sACN on its default pair
    const both = universeRows(rows, [heard('sacn:2')], [stored('artnet:0.0.1', { protocol: 'both' })]);
    expect(both.find((u) => u.id === 'sacn:2')?.text).toBe('feeds A 0.0.1');
  });

  it('leaves out never heard universes, unpatched fixtures and layers above the count', () => {
    const out = universeRows(buildFixtures([at('Layer 1', 'artnet:0.0.2', 0), at('Layer 9', 'artnet:0.0.3', 1)], 8, null), [live('artnet:0.0.3'), live('artnet:0.0.2')], undefined);
    expect(out).toEqual([]);
  });

  it('drops a heard, unused universe after its loss timeout and never shows red without fixtures', () => {
    const rows = buildFixtures(standard, 8, null);
    expect(universeRows(rows, [heard('sacn:9', 2.4)], undefined).map((u) => u.id)).toContain('sacn:9');
    expect(universeRows(rows, [heard('sacn:9', 30)], undefined).map((u) => u.id)).not.toContain('sacn:9');
    expect(universeRows(rows, [heard('sacn:9', 9)], [stored('sacn:9', { lossTimeout: 10 })]).find((u) => u.id === 'sacn:9')?.text).toBe('heard, nothing patched');
    // stored and quiet: stays, not used, yellow
    const quiet = universeRows(rows, [heard('sacn:9', 30)], [stored('sacn:9')]).find((u) => u.id === 'sacn:9')!;
    expect([quiet.text, quiet.health, quiet.state]).toEqual(['not used', { tone: 'yellow', text: 'quiet' }, 'quiet']);
    // a patched universe that is lost stays red
    expect(universeRows(rows, [heard('artnet:0.0.0', 30)], undefined)[0]!.health).toEqual({ tone: 'red', text: 'lost' });
  });

  it('keeps a heard universe the user has open or monitors after its loss timeout, quiet and yellow', () => {
    const rows = buildFixtures(standard, 8, null);
    const kept = universeRows(rows, [heard('sacn:9', 2.6)], undefined, ['sacn:9']).find((u) => u.id === 'sacn:9');
    expect(kept && [kept.text, kept.tone, kept.health, kept.state]).toEqual(['heard, nothing patched', 'warn', { tone: 'yellow', text: 'quiet' }, 'quiet']);
    expect(universeRows(rows, [heard('sacn:9', 2.6)], undefined, ['artnet:0.0.0']).map((u) => u.id)).not.toContain('sacn:9');
    // keep never brings back a universe that was never heard
    expect(universeRows(rows, [live('sacn:9')], undefined, ['sacn:9']).map((u) => u.id)).not.toContain('sacn:9');
  });

  it('names the pill state without the packet count', () => {
    const rows = buildFixtures(standard, 8, null);
    const out = universeRows(rows, [{ ...heard('artnet:0.0.0'), active: true }, heard('artnet:0.0.1', 1.2), heard('sacn:9', 30)], [stored('sacn:9')]);
    expect(out.map((u) => [u.id, u.state])).toEqual([['artnet:0.0.0', 'receiving'], ['artnet:0.0.1', 'quiet'], ['sacn:9', 'quiet']]);
    expect(universeRows(rows, [heard('artnet:0.0.0', 30)], undefined).map((u) => u.state)).toEqual(['lost', 'never seen']);
  });

  it('offers every universe of the panel in the fixture universe select', () => {
    const patch = [...standard, at('Layer 3', 'sacn:40', 0)];
    const lives = [heard('sacn:9'), live('artnet:3.0.0'), heard('sacn:7')];
    const settings = [stored('artnet:0.0.9'), stored('artnet:0.0.0', { protocol: 'sacn', pair: 'sacn:7' })];
    const known = universeRows(buildFixtures(patch, 8, null, [1, 2]), lives, settings).map((u) => u.id);
    expect(known).toContain('artnet:0.0.9');
    const options = universeOptions(patch, lives, settings);
    expect(known.filter((id) => !options.includes(id))).toEqual([]);
  });
});
