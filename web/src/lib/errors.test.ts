// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
import { describe, expect, it } from 'vitest';
import { errorHint, isRootSwitch, withMessage, type UIMessage } from './errors';

describe('errors', () => {
  it('says what to do after a cue refusal: GO at the last cue, Back at the first, a missing number', () => {
    expect(errorHint('notFound', 'no next cue')).toBe('The last cue in the list is current — Back or Go to fires another one.');
    expect(errorHint('notFound', 'no previous cue')).toBe('No cue before the current one — GO fires the next cue, Go to any other.');
    expect(errorHint('notFound', 'no cue 7')).toBe('No cue has that number — check it against the cue list.');
    expect(errorHint('notFound', 'no project version Doors')).toBe('');
  });
  it('keeps one Recent messages row for a held or repeated refusal', () => {
    const entry = (id: number, at: number, message = 'no next cue'): UIMessage => ({ id, at, code: 'notFound', message, hint: '' });
    let messages: UIMessage[] = [entry(1, 0, 'the show is locked; unlock it first (programmer)')];
    for (let i = 0; i < 10; i++) messages = withMessage(messages, entry(2 + i, 100 + i * 100));
    expect(messages.map((m) => [m.id, m.at])).toEqual([[2, 1000], [1, 0]]);
    messages = withMessage(messages, entry(20, 2000, 'no previous cue'));
    expect(messages.map((m) => m.message)).toEqual(['no previous cue', 'no next cue', 'the show is locked; unlock it first (programmer)']);
    for (let i = 0; i < 25; i++) messages = withMessage(messages, entry(30 + i, 3000, `no cue ${i}`));
    expect(messages).toHaveLength(20);
  });
  it('maps known codes to a next step', () => {
    expect(errorHint('showLocked')).toContain('press L');
    expect(errorHint('forbidden')).toContain('programmer');
    expect(errorHint('notReady')).toContain('System');
    expect(errorHint('whatever')).toBe('');
  });
  it('keeps the readiness hint byte for byte for a real readiness refusal', () => {
    const hint = 'Show mode is blocked by failed readiness checks — open System to fix or acknowledge them.';
    expect(errorHint('notReady')).toBe(hint);
    expect(errorHint('notReady', 'readiness: outputs, spotlight')).toBe(hint);
  });
  it('does not send a library root switch to System (B239)', () => {
    const hint = errorHint('notReady', 'readiness: libraryRootChanging');
    expect(hint).toBe('Show mode was refused: the library root is being switched; try again in a few seconds.');
    expect(hint).not.toContain('readiness');
  });
  it('tells the root switch from a readiness refusal, for the banner and the popover', () => {
    expect(isRootSwitch('readiness: libraryRootChanging')).toBe(true);
    expect(isRootSwitch('readiness: outputs, spotlight')).toBe(false);
    expect(isRootSwitch('readiness: libraryRootChanging, outputs')).toBe(false);
  });
});
