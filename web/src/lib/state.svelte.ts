// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
import { FanousClient, type ConnectionState, type Doc, type PreviewInfo, type StreamDescription } from './client';
import { errorHint, TOAST_MS, type UIMessage } from './errors';
import { playSteps } from './layers';
import { send } from './media';
import { applyPatch } from './patch';
import { lostRole, roleRank, storedRole } from './role';
import { lockTitle } from './show';
import { emptyLive, emptyProject, restoreKeys, type LiveDoc, type ProjectDoc } from './docs';
import type { CommandArgs, CommandName, JSONValue, Role } from './protocol';

/** One deep `$state` tree: patches mutate it in place, so only the touched paths re-render. */
export const app = $state({
  connection: 'connecting' as ConnectionState,
  detail: '' as string,
  role: 'monitor' as Role,
  /** the role this device logged in as and the engine no longer grants (it restarted, or the session ran out): a banner asks to log in again (B184) */
  lostRole: null as Role | null,
  rev: 0,
  project: structuredClone(emptyProject) as ProjectDoc,
  live: structuredClone(emptyLive) as LiveDoc,
  caps: {} as Doc,
  /** last refused command, for a toast */
  lastError: null as { code: string; message: string } | null,
  /** the last 20 refusals, newest first */
  messages: [] as UIMessage[],
});

/** Transient UI state shared by the shell: the "Undo" toast and the shortcut overlay. */
export const shell = $state({
  toast: null as { id: number; text: string } | null,
  help: false,
});

let messageId = 0;
let toastTimer: ReturnType<typeof setTimeout> | null = null;

/** "Removed X. Undo" for 8 s; Undo runs the engine's `undo`. Replaces a toast that is still showing. */
export function toastUndo(text: string): void {
  if (toastTimer) clearTimeout(toastTimer);
  const id = ++messageId;
  shell.toast = { id, text };
  toastTimer = setTimeout(() => {
    if (shell.toast?.id === id) shell.toast = null;
  }, TOAST_MS);
}

export function dismissToast(): void {
  if (toastTimer) clearTimeout(toastTimer);
  shell.toast = null;
}

export function can(role: Role): boolean {
  return roleRank[app.role] >= roleRank[role];
}

/** The title of a disabled programmer control: the role is lower or the show is locked; undefined when it may be used. */
export function programmerLock(): string | undefined {
  return lockTitle('programmer', can('programmer'), app.project.showLock);
}

/** A choice remembered per browser. Blocked storage (private mode) reads as unset and forgets: the choice lasts for this page only. */
export const prefs = {
  get(key: string): string | undefined {
    try {
      return localStorage.getItem(key) ?? undefined;
    } catch {
      return undefined;
    }
  },
  set(key: string, value: string): void {
    try {
      localStorage.setItem(key, value);
    } catch {
      // blocked storage
    }
  },
};

const roleKey = 'fanous.role';

/** Login and Log out: the role this device asks for from now on ("" after Log out: the highest it may have). */
export function rememberRole(role: Role | ''): void {
  prefs.set(roleKey, role);
  app.lostRole = null;
}

function clientId(): string {
  const existing = prefs.get('fanous.clientId');
  if (existing) return existing;
  const id = crypto.randomUUID();
  prefs.set('fanous.clientId', id);
  return id;
}

/** The shell opens the UI with `?token=` from its 0600 file; the token leaves the URL at once. */
function shellToken(): string | undefined {
  const params = new URLSearchParams(location.search);
  const token = params.get('token') ?? undefined;
  if (token) {
    params.delete('token');
    const query = params.toString();
    history.replaceState(null, '', location.pathname + (query ? `?${query}` : '') + location.hash);
  }
  return token;
}

const binaryListeners = new Map<number, (kind: number, payload: Uint8Array) => void>();
const streamListeners = new Map<number, (description: StreamDescription) => void>();
const token = shellToken();

/** Headers for REST calls that change state (ingest, upload): the shell's token when we have it; browsers rely on the session cookie. */
export function authHeaders(): Record<string, string> {
  return token ? { Authorization: `Bearer ${token}` } : {};
}

/** A state-changing POST, with `body` as JSON when given; resolves to an error message, or null when the engine accepted it. */
export function post(url: string, body?: unknown): Promise<string | null> {
  const headers = authHeaders();
  return send(url, body === undefined ? { method: 'POST', headers } : { method: 'POST', headers: { ...headers, 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
}

export const client = new FanousClient(
  {
    url: `${location.protocol === 'https:' ? 'wss' : 'ws'}://${location.host}/ws`,
    clientId: clientId(),
    // the role last logged in as, read at every hello: an operator iPad asks for operator again after a restart instead of
    // being handed the highest open role; never logged in: programmer, the highest the engine grants (B184). The app
    // window (the shell's token) is always programmer.
    get role() {
      return (token ? undefined : storedRole(prefs.get(roleKey))) ?? 'programmer';
    },
    token,
  },
  {
    onDocs(welcome) {
      if (welcome.role) {
        app.role = welcome.role;
        app.lostRole = token ? null : lostRole(welcome.role, storedRole(prefs.get(roleKey)));
      }
      app.rev = welcome.rev;
      if (welcome.caps) app.caps = welcome.caps;
      app.project = { ...structuredClone(emptyProject), ...(welcome.project as unknown as ProjectDoc) };
      app.live = { ...structuredClone(emptyLive), ...(welcome.live as unknown as LiveDoc) };
    },
    onPatch(doc, ops, rev) {
      try {
        applyPatch((doc === 'project' ? app.project : app.live) as unknown as JSONValue, ops);
        if (doc === 'project') restoreKeys(app.project as unknown as Record<string, unknown>, emptyProject);
        app.rev = rev;
      } catch {
        client.requestSnapshot();
      }
    },
    onState(state, detail) {
      app.connection = state;
      app.detail = detail ?? '';
    },
    onBinary(kind, stream, payload) {
      binaryListeners.get(stream)?.(kind, payload);
    },
    onStream(description) {
      streamListeners.get(description.id)?.(description);
    },
  },
);

/** Runs a command and records a refusal for the UI. */
export async function cmd<N extends CommandName>(name: N, args?: CommandArgs[N]): Promise<JSONValue | undefined> {
  try {
    const result = await client.cmd(name, args);
    app.lastError = null;
    return result;
  } catch (error) {
    const refusal = error as { code: string; message: string };
    app.lastError = refusal;
    const { code, message } = refusal;
    // newest first, at most 20
    app.messages = [{ id: ++messageId, at: Date.now(), code, message, hint: errorHint(code, message) }, ...app.messages].slice(0, 20);
    return undefined;
  }
}

/** Lock or unlock the show. Locking is harmless; unlocking while show mode is on asks first (the one routine confirm left). */
export async function toggleLock(): Promise<void> {
  if (!can('programmer')) return;
  if (!app.project.showLock) {
    await cmd('show.lock');
    return;
  }
  if (app.live.show.mode && !confirm('Show mode is on. Unlock the show? Configuration commands are accepted again.')) return;
  await cmd('show.unlock');
}

/** Puts a file on a layer from the UI (source ui): folder, file, and full intensity when the layer is dark. */
export async function playOnLayer(n: number, folder: number, file: number): Promise<boolean> {
  const fixture = `Layer ${n}`;
  for (const step of playSteps(app.live.dmx.fixtures[fixture], folder, file)) {
    if ((await cmd('fixture.set', { fixture, ...step })) === undefined) return false;
  }
  return true;
}

/** A binary stream's frames to `listener` once the engine names its id; resolves with its stop. */
async function listen(idPromise: Promise<number>, listener: (payload: Uint8Array) => void): Promise<() => void> {
  const id = await idPromise;
  binaryListeners.set(id, (_kind, payload) => listener(payload));
  return () => {
    binaryListeners.delete(id);
    client.unsubscribe(id);
  };
}

export function subscribeDMX(universe: string, listener: (payload: Uint8Array) => void): Promise<() => void> {
  return listen(client.subscribeDMX(universe), listener);
}

/** Canvas preview: H.264 access units (kind 1) or JPEGs (kind 2) plus the decoder description for H.264. */
export async function subscribePreview(
  codec: 'avc' | 'jpeg',
  onFrame: (kind: number, payload: Uint8Array) => void,
  onDescription: (description: StreamDescription) => void,
  target = 'canvas',
  w?: number,
): Promise<PreviewInfo & { stop: () => void }> {
  const info = await client.subscribePreview(codec, target, w);
  binaryListeners.set(info.id, onFrame);
  streamListeners.set(info.id, onDescription);
  const existing = client.descriptions.get(info.id);
  if (existing) onDescription(existing);
  return {
    ...info,
    stop: () => {
      binaryListeners.delete(info.id);
      streamListeners.delete(info.id);
      client.unsubscribe(info.id);
    },
  };
}

/** Live layer thumbnails (B29): every frame of the `thumbs` stream (`parseThumbFrame`); resolves with its stop. */
export function subscribeThumbs(onFrame: (payload: Uint8Array) => void): Promise<() => void> {
  return listen(client.subscribeThumbs(), onFrame);
}
