// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
// The role a device asks for on hello (B184): the one it last logged in as, kept per browser.
import type { Role } from './protocol';

export const roleRank: Record<Role, number> = { monitor: 0, operator: 1, programmer: 2 };

/** A stored role; undefined for nothing stored, a cleared value ("" after Log out) or anything else. */
export function storedRole(value: string | undefined): Role | undefined {
  return value !== undefined && Object.hasOwn(roleRank, value) ? (value as Role) : undefined;
}

/** The role a `hello` asks for: programmer for the app window (the shell's token) and for a browser that never logged
 *  in or logged out; otherwise the role it last logged in as, so an operator iPad asks for operator again after a
 *  restart instead of being handed the highest open role. */
export function roleToAsk(token: string | undefined, stored: string | undefined): Role {
  return (token ? undefined : storedRole(stored)) ?? 'programmer';
}

/** The role this device logged in as and did not get back (a restart or an expired session); null when it has it. */
export function lostRole(granted: Role, stored: Role | undefined): Role | null {
  return stored !== undefined && roleRank[granted] < roleRank[stored] ? stored : null;
}
