// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md
import { afterEach, describe, expect, it, vi } from 'vitest';
import { FanousClient } from './client';

/** A connected client on a fake socket; `deliver` plays a server message. */
function connected() {
  const socket = { readyState: WebSocket.OPEN, send() {}, close() {} } as unknown as WebSocket;
  const onState = vi.fn();
  const client = new FanousClient({ url: 'wss://test/ws', clientId: 't', role: 'programmer', socket: () => socket }, { onDocs() {}, onPatch() {}, onState });
  client.connect();
  const deliver = (message: object) => socket.onmessage?.({ data: JSON.stringify(message) } as MessageEvent);
  return { client, socket, onState, deliver };
}

describe('FanousClient preview subscriptions (B62)', () => {
  it('rejects a refused request and gives the next reply to the next request', async () => {
    const { client, onState, deliver } = connected();
    const refused = client.subscribePreview('avc', 'canvas:2');
    const accepted = client.subscribePreview('avc', 'canvas');
    deliver({ t: 'error', id: 7, stream: 'preview', code: 'badTarget', message: 'preview target canvas:2 is not …' });
    deliver({ t: 'sub', id: 8, stream: 'preview', codec: 'avc', w: 640, h: 360, fps: 30, target: 'canvas' });
    await expect(refused).rejects.toEqual({ code: 'badTarget', message: 'preview target canvas:2 is not …' });
    await expect(accepted).resolves.toMatchObject({ id: 8, codec: 'avc' });
    expect(onState).toHaveBeenCalledTimes(1);  // 'connecting' only: a refusal is the request's, not the connection's
  });

  it('leaves waiting requests alone when a running stream ends (an error with an id and no stream)', async () => {
    const { client, onState, deliver } = connected();
    const waiting = client.subscribePreview('jpeg', 'canvas');
    deliver({ t: 'error', id: 3, code: 'badTarget', message: 'preview target canvas:2 no longer exists' });
    expect(onState).toHaveBeenLastCalledWith('open', 'badTarget: preview target canvas:2 no longer exists');
    deliver({ t: 'sub', id: 9, stream: 'preview', codec: 'jpeg', w: 640, h: 360, fps: 5, target: 'canvas' });
    await expect(waiting).resolves.toMatchObject({ id: 9 });
  });

  it('rejects waiting requests when the connection closes', async () => {
    const { client, socket } = connected();
    const waiting = client.subscribePreview('avc');
    socket.onclose?.({ code: 1006, reason: '' } as CloseEvent);
    await expect(waiting).rejects.toMatchObject({ code: 'offline' });
    client.close();
  });
});

describe('FanousClient thumbnail subscriptions (B29)', () => {
  it('resolves with the stream id, rejects a refusal and does not mix with preview replies', async () => {
    const { client, onState, deliver } = connected();
    const refused = client.subscribeThumbs();
    const preview = client.subscribePreview('avc');
    const thumbs = client.subscribeThumbs();
    deliver({ t: 'error', id: 4, stream: 'thumbs', code: 'noPreview', message: 'the engine is not rendering' });
    deliver({ t: 'sub', id: 5, stream: 'preview', codec: 'avc', w: 640, h: 360, fps: 30, target: 'canvas' });
    deliver({ t: 'sub', id: 6, stream: 'thumbs', w: 160, fps: 4 });
    await expect(refused).rejects.toEqual({ code: 'noPreview', message: 'the engine is not rendering' });
    await expect(preview).resolves.toMatchObject({ id: 5 });
    await expect(thumbs).resolves.toBe(6);
    expect(onState).toHaveBeenCalledTimes(1);
  });
});

describe('FanousClient resync (B304)', () => {
  afterEach(() => {
    vi.useRealTimers();
  });

  it('reconnects when the engine drops it instead of sending a snapshot, and takes patches again after the welcome', () => {
    vi.useFakeTimers();
    const sockets: WebSocket[] = [];
    const sent: string[] = [];
    const onState = vi.fn();
    const onPatch = vi.fn();
    const onDocs = vi.fn();
    const make = () => {
      const socket = { readyState: WebSocket.OPEN, send: (text: string) => sent.push(text), close() {} } as unknown as WebSocket;
      sockets.push(socket);
      return socket;
    };
    const client = new FanousClient({ url: 'wss://test/ws', clientId: 't', role: 'programmer', socket: make }, { onDocs, onPatch, onState });
    client.connect();
    const deliver = (message: object) => sockets.at(-1)!.onmessage?.({ data: JSON.stringify(message) } as MessageEvent);
    sockets[0]!.onopen?.(new Event('open'));
    deliver({ t: 'welcome', rev: 1, role: 'programmer', caps: {}, project: {}, live: {} });
    deliver({ t: 'patch', doc: 'live', rev: 3, ops: [] });  // a gap: the client asks for a snapshot and waits
    expect(JSON.parse(sent.at(-1)!)).toEqual({ t: 'snapshot' });
    deliver({ t: 'patch', doc: 'live', rev: 4, ops: [] });
    expect(onPatch).not.toHaveBeenCalled();
    // the engine's send queue refused the snapshot: it closes the connection (StateStore.send(to:setup:make:))
    sockets[0]!.onclose?.({ code: 1008, reason: 'cannot keep up with project changes' } as CloseEvent);
    expect(onState).toHaveBeenLastCalledWith('closed', 'cannot keep up with project changes');
    vi.advanceTimersByTime(1000);
    expect(sockets).toHaveLength(2);
    sockets[1]!.onopen?.(new Event('open'));
    expect(JSON.parse(sent.at(-1)!)).toMatchObject({ t: 'hello' });
    deliver({ t: 'welcome', rev: 9, role: 'programmer', caps: {}, project: { name: 'Tour' }, live: {} });
    expect(onDocs).toHaveBeenLastCalledWith(expect.objectContaining({ rev: 9, project: { name: 'Tour' } }));
    expect(onState).toHaveBeenLastCalledWith('open');
    deliver({ t: 'patch', doc: 'live', rev: 10, ops: [] });
    expect(onPatch).toHaveBeenCalledWith('live', [], 10);
    client.close();
  });
});

describe('FanousClient hello (B184)', () => {
  it('reads the role to ask for at every connect, so a login changes what the next hello asks for', () => {
    const sent: string[] = [];
    const sockets: WebSocket[] = [];
    const make = () => {
      const socket = { readyState: WebSocket.OPEN, send: (text: string) => sent.push(text), close() {} } as unknown as WebSocket;
      sockets.push(socket);
      return socket;
    };
    let stored: 'operator' | 'programmer' = 'programmer';
    const options = { url: 'wss://test/ws', clientId: 't', socket: make, get role() { return stored; } };
    const client = new FanousClient(options, { onDocs() {}, onPatch() {}, onState() {} });
    client.connect();
    sockets[0]!.onopen?.(new Event('open'));
    stored = 'operator';  // a login as operator, then the reconnect Login does
    client.close();
    client.connect();
    sockets[1]!.onopen?.(new Event('open'));
    expect(sent.map((text) => JSON.parse(text).role)).toEqual(['programmer', 'operator']);
    client.close();
  });
});
