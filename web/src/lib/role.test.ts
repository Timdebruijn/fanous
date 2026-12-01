// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
import { describe, expect, it } from 'vitest';
import { lostRole, roleToAsk, storedRole } from './role';

describe('the role asked for on hello (B184)', () => {
  it('reads only a real role', () => {
    expect(storedRole('operator')).toBe('operator');
    expect(storedRole(undefined)).toBeUndefined();
    expect(storedRole('')).toBeUndefined();  // after Log out
    expect(storedRole('toString')).toBeUndefined();
    expect(storedRole('admin')).toBeUndefined();
  });

  it('asks for the stored role, programmer without one and always programmer with the shell token', () => {
    expect(roleToAsk(undefined, 'operator')).toBe('operator');
    expect(roleToAsk(undefined, 'monitor')).toBe('monitor');
    expect(roleToAsk(undefined, undefined)).toBe('programmer');
    expect(roleToAsk(undefined, '')).toBe('programmer');  // after Log out
    expect(roleToAsk('shell-token', 'monitor')).toBe('programmer');
  });

  it('names a role the engine no longer grants, never a first visit or a higher grant', () => {
    expect(lostRole('monitor', 'operator')).toBe('operator');  // an iPad after an engine restart
    expect(lostRole('operator', 'programmer')).toBe('programmer');
    expect(lostRole('operator', 'operator')).toBeNull();
    expect(lostRole('programmer', 'operator')).toBeNull();
    expect(lostRole('monitor', undefined)).toBeNull();  // never logged in: programmer is asked for, monitor is fine
  });
});
