// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
import { describe, expect, it, vi } from 'vitest';
import { ChunkHold, DescriptionHolds, classChanged, latestOnly, otherShape, previewClass, wantedWidth } from './preview';

const resolveIn = (ms: number, stop: () => void) => new Promise<() => void>((r) => setTimeout(() => r(stop), ms));

describe('latestOnly', () => {
  it('stops a subscription that resolves after a newer one began', async () => {
    const latest = latestOnly();
    const [stopA, stopB] = [vi.fn(), vi.fn()];
    // layer:1 is slow; layer:2 starts before it resolves and wins
    const first = latest.begin();
    const a = resolveIn(20, stopA).then((stop) => first.keep(stop));
    const second = latest.begin();
    expect(first.current()).toBe(false);
    expect(second.keep(await resolveIn(1, stopB))).toBe(true);
    expect(await a).toBe(false);
    expect(stopA).toHaveBeenCalledOnce();
    expect(stopB).not.toHaveBeenCalled();
  });

  it('stops a pending subscription after cancel', () => {
    const latest = latestOnly();
    const pending = latest.begin();
    latest.cancel();
    const stop = vi.fn();
    expect(pending.current()).toBe(false);
    expect(pending.keep(stop)).toBe(false);
    expect(stop).toHaveBeenCalledOnce();
  });
});

describe('preview size', () => {
  it('asks for the rendered width in device pixels and maps it to the class the engine picks', () => {
    expect(wantedWidth(300, 2)).toBe(600);
    expect(wantedWidth(300.2, 1)).toBe(301);
    expect(wantedWidth(0, 2)).toBeUndefined();
    expect(wantedWidth(500, 0)).toBe(500);
    expect([100, 320, 321, 600, 640, 641, 961, 4000].map(previewClass)).toEqual([320, 320, 640, 640, 640, 960, 1280, 1280]);
  });

  it('re-subscribes only when a resize crosses into another class', () => {
    expect(classChanged(600, 630)).toBe(false);
    expect(classChanged(630, 700)).toBe(true);
    expect(classChanged(1300, 2000)).toBe(false);
    expect(classChanged(undefined, 600)).toBe(false); // no width yet: the engine's 640
    expect(classChanged(undefined, 300)).toBe(true);
  });

  it('keeps the class within 5 % past its edges', () => {
    expect(classChanged(640, 660)).toBe(false); // 3 % over 640
    expect(classChanged(640, 680)).toBe(true);
    expect(classChanged(700, 630)).toBe(false); // the 960 stream stays for a box 2 % under 640
    expect(classChanged(700, 600)).toBe(true);
  });
});

describe('otherShape', () => {
  it('takes a stream of the box shape at any size class as the same shape', () => {
    expect(otherShape(640, 360, '16 / 9')).toBe(false);
    expect(otherShape(320, 180, '1920 / 1080')).toBe(false);
    expect(otherShape(554, 414, '1440 / 1080')).toBe(false);  // 4:3 in the 640 class (B32)
    expect(otherShape(276, 206, '4 / 3')).toBe(false);  // 4:3 in the 320 class: 207 lines rounded down to even
    expect(otherShape(320, 40, '3840 / 480')).toBe(false);  // an 8:1 strip in the 320 class
  });

  it("flags the canvas stream in an output region's box", () => {
    expect(otherShape(640, 360, '1440 / 1080')).toBe(true);
    expect(otherShape(640, 360, '1920 / 1000')).toBe(true);
  });

  it('flags nothing without a size or an aspect', () => {
    expect(otherShape(0, 0, '16 / 9')).toBe(false);
    expect(otherShape(640, 360, '')).toBe(false);
    expect(otherShape(640, 360, 'auto')).toBe(false);
  });
});

describe('ChunkHold', () => {
  const unit = (key: boolean, n: number) => new Uint8Array([key ? 1 : 0, n]);
  it('holds from the first key frame on, in order, and hands them over once', () => {
    const hold = new ChunkHold();
    hold.push(unit(false, 1));  // a delta before any key frame cannot decode
    hold.push(unit(true, 2));
    hold.push(unit(false, 3));
    expect(hold.take().map((u) => u[1])).toEqual([2, 3]);
    expect(hold.take()).toEqual([]);
  });
  it('past its bound starts again at the next key frame', () => {
    const hold = new ChunkHold(3);
    for (const [key, n] of [[true, 1], [false, 2], [false, 3], [false, 4], [true, 5], [false, 6]] as const) hold.push(unit(key, n));
    expect(hold.take().map((u) => u[1])).toEqual([5, 6]);
  });
});

describe('DescriptionHolds', () => {
  const unit = (key: boolean, n: number) => new Uint8Array([key ? 1 : 0, n]);
  it('gives a description that resolves after a newer one nothing, and the newer one only its own frames', () => {
    const holds = new DescriptionHolds();
    const first = holds.begin();
    holds.push(unit(true, 1));  // the first stream's key frame
    const second = holds.begin();
    holds.push(unit(true, 2));
    holds.push(unit(false, 3));
    expect(holds.finish(first)).toBeNull();  // its check resolved late: it must not build a decoder
    expect(holds.active).toBe(true);
    expect(holds.finish(second)?.map((u) => u[1])).toEqual([2, 3]);
    expect(holds.active).toBe(false);
  });
  it('a failure of a replaced description is not the stream\'s', () => {
    const holds = new DescriptionHolds();
    const first = holds.begin();
    const second = holds.begin();
    expect(holds.drop(first)).toBe(false);
    expect(holds.drop(second)).toBe(true);
  });
});
