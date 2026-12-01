<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->
<script lang="ts">
  // The live inputs of folder 0, the audio inputs and the permissions they need (DESIGN §12.1, B137 steps 1 and 2).
  // Media's folder 0 stays the picker; the timecode settings stay on Show, "Use for timecode" is a second way to them.
  import LevelMeter from '../components/LevelMeter.svelte';
  import type { AudioInputDoc } from '../lib/docs';
  import { ZERO_RANGES, folderZeroItems, layersShowing, renumberEffect, signalText, zeroCaption, zeroDot, zeroGroups, type FolderZeroItem } from '../lib/layers';
  import { go, route } from '../lib/router.svelte';
  import { ltcInput, timecodeBadge, timecodeOn } from '../lib/show';
  import { app, cmd, programmerLock } from '../lib/state.svelte';
  import { permissionRow, plural } from '../lib/system';

  const capture = $derived(app.live.capture);
  const items = $derived(folderZeroItems(app.live.syphon?.servers, capture).filter((i) => i.kind !== 'generator'));
  const groups = $derived(
    zeroGroups(items, capture)
      .filter((g) => g.kind !== 'generator')
      // not running (in use counts as running): their numbers can be forgotten (B69, B73)
      .map((g) => ({ ...g, notRunning: g.list.filter((i) => !i.running && !i.inUse).length })),
  );
  // capture.forget without a file sweeps cameras and displays (1–28) at once, so one button above the cameras covers both
  const captureNotRunning = $derived(groups.filter((g) => g.kind === 'capture' || g.kind === 'screen').reduce((n, g) => n + g.notRunning, 0));
  const unnumbered = $derived(app.live.syphon?.unnumbered ?? []);
  const showing = $derived(layersShowing(app.live.layers));
  /** the first layer showing a folder 0 file: its status carries the input's signal (a Syphon layer's carries no size) */
  const openOn = (file: number) => app.live.layers.find((l) => l.folder === 0 && l.file === file);
  const picked = $derived(items.find((i) => String(i.file) === route.item));
  const audioInputs = $derived(app.live.audio?.inputs ?? []);
  /** an audio input has no folder 0 number: it is selected by name (`#/inputs/audio:<name>`) */
  const audioKey = (input: AudioInputDoc) => `audio:${encodeURIComponent(input.name)}`;
  const pickedAudio = $derived(audioInputs.find((i) => audioKey(i) === route.item));
  const tc = $derived(app.project.timecode);
  // while LTC is open the engine names the device it opened (live.timecode.device; "" otherwise)
  const ltc = $derived(ltcInput(tc, audioInputs, app.live.timecode.device));
  const ltcOn = $derived(timecodeOn(tc) && tc.source === 'ltc');
  let channelPick = $state<Record<string, number>>({});
  /** the timecode source set to LTC on this device and channel, as one `timecode.set` (one undo step); the switch stays */
  function useForTimecode(input: AudioInputDoc, channel: number) {
    void cmd('timecode.set', { path: '', value: { ...tc, source: 'ltc', device: input.name, channel } });
  }
  const editLock = $derived(programmerLock());
  const authorizeLock = $derived(editLock ?? (app.live.show.mode ? 'Leave show mode first' : undefined));
  // B343: a Syphon server gets a number only when it is picked here; a console selects by number
  const syphonFull = $derived((app.live.syphon?.servers.length ?? 0) >= 20);
  const numberLock = $derived(editLock ?? (syphonFull ? 'All 20 numbers are taken: forget a server that is not running first' : undefined));
  /** gives the server the lowest free number and selects it */
  async function numberServer(server: string) {
    const file = await cmd('syphon.number', { server });
    if (typeof file === 'number') go('inputs', String(file), true);
  }

  const KIND = { capture: 'Camera or capture card', screen: 'Display', syphon: 'Syphon server', generator: '' } as const;
  const NOUN = { capture: 'device', screen: 'display', syphon: 'server', generator: '' } as const;
  const shownOn = (kind: 'capture' | 'screen') => app.live.layers.some((l) => l.folder === 0 && (kind === 'capture' ? l.file >= 1 && l.file <= 20 : l.file >= 21 && l.file <= 28));
  const permissions = $derived.by(() => {
    const p = capture?.permissions;
    if (!p) return [];
    return [
      ...((capture?.devices.length ?? 0) > 0 ? [{ kind: 'camera' as const, label: 'Camera', row: permissionRow('camera', p.camera, shownOn('capture')) }] : []),
      ...((capture?.screens?.length ?? 0) > 0 ? [{ kind: 'screen' as const, label: 'Screen recording', row: permissionRow('screen', p.screen, shownOn('screen')) }] : []),
      // LTC is the one input that needs the microphone: shown and yellow while timecode is set to LTC, the switch aside
      // (the operator may turn it on during a show, as readiness counts it)
      ...(tc.source === 'ltc' && p.microphone ? [{ kind: 'microphone' as const, label: 'Microphone (LTC)', row: permissionRow('microphone', p.microphone, true) }] : []),
    ];
  });
  const model = (item: FolderZeroItem) => {
    const m = item.kind === 'capture' ? app.project.capture?.[String(item.file)]?.model : undefined;
    return m && m !== item.name ? m : undefined;
  };

  async function forget(kind: FolderZeroItem['kind'], file?: number) {
    const args = file === undefined ? {} : { file };
    const done = await (kind === 'syphon' ? cmd('syphon.forget', args) : cmd('capture.forget', args));
    // a freed number goes to the next new input: the selection must not move to it
    if (done !== undefined && picked && !picked.running && !picked.inUse) go('inputs', '', true);
  }
  /** the Number field's text per input; all drafts go when an input moves (a swap moves two) */
  let numberDraft = $state<Record<string, string>>({});
  let renumbering = $state(false);
  /** a free number moves the input, a taken one swaps the two (B137 step 3); the selection follows it. One at a time:
   * a second Enter before the answer would swap back. */
  async function renumber(item: FolderZeroItem, to: number) {
    if (renumbering) return;
    renumbering = true;
    const done = await cmd(item.kind === 'syphon' ? 'syphon.renumber' : 'capture.renumber', { file: item.file, to });
    renumbering = false;
    if (done === undefined) return;
    numberDraft = {};
    go('inputs', String(to), true);
  }
</script>

<div class="toolbar">
  <div>
    <h1>Inputs</h1>
    <div class="caption">The cameras, capture cards and displays of this Mac and the Syphon servers of other apps. A console selects them as folder 0, file n; put one on a layer from Media › folder 0 or the layer panel.</div>
  </div>
</div>

{#if permissions.length > 0}
  <section class="panel" aria-labelledby="permissions-title">
    <header class="phead"><h2 id="permissions-title">Permissions</h2></header>
    <ul aria-label="Permissions">
      {#each permissions as { kind, label, row } (kind)}
        <li class="list-row item">
          <span class="dot dot-{row.tone}" aria-hidden="true"></span>
          <span class="grow">{label}</span>
          <span class="muted">{row.word}</span>
          {#if row.authorize}
            <button type="button" class="btn" disabled={authorizeLock !== undefined} title={authorizeLock} onclick={() => void cmd('capture.authorize', { kind })}>Authorize {kind}</button>
          {/if}
          <!-- always rendered, so the live region announces the caption when it appears -->
          <span class="caption" role="status">{row.caption ?? ''}</span>
        </li>
      {/each}
    </ul>
    {#if capture?.permissions?.camera === 'denied'}
      <p class="caption empty">Camera denied: allow Fanous under System Settings › Privacy & Security › Camera.</p>
    {/if}
    {#if tc.source === 'ltc' && capture?.permissions?.microphone === 'denied'}
      <p class="caption empty">Microphone denied: allow Fanous under System Settings › Privacy & Security › Microphone.</p>
    {/if}
    {#if (capture?.screens?.length ?? 0) > 0}
      <p class="caption empty">Screen recording: macOS asks again about once a month; before a show, check the readiness item Screen recording granted on the System screen.</p>
    {/if}
  </section>
{/if}

<div class="cols">
  <section class="list" aria-label="Inputs">
    {#each groups as group (group.kind)}
      <div class="head">
        <h2>{group.title}</h2>
        {#if group.kind === 'syphon' && group.notRunning > 1}
          <button class="btn" disabled={editLock !== undefined} title={editLock ?? 'Free the numbers of every server that is not running (undo brings them back)'}
            onclick={() => void forget(group.kind)}>Forget all not running</button>
        {:else if group.kind === 'capture' && captureNotRunning > 1}
          <button class="btn" disabled={editLock !== undefined} title={editLock ?? 'Free the numbers of every camera, capture card and display that is not running (undo brings them back)'}
            onclick={() => void forget(group.kind)}>Forget all not running (cameras and displays)</button>
        {/if}
      </div>
      {#if group.kind === 'syphon' && unnumbered.length > 0}
        <p class="caption">Not numbered: a console selects a Syphon server by its number, so press Number once before a console can select it.</p>
        <ul class="panel" aria-label="Syphon servers without a number">
          <!-- two engines' canvases share a name: keyed by place -->
          {#each unnumbered as server, i (i)}
            <li class="list-row item">
              <span class="num mono">—</span>
              <span class="dot dot-green" aria-hidden="true"></span>
              <span class="ellipsis grow" title={server}>Syphon: {server}</span>
              <button type="button" class="btn" disabled={numberLock !== undefined} title={numberLock ?? 'Give it the lowest free number from 150; it keeps it until you forget it'}
                onclick={() => void numberServer(server)}>Number</button>
            </li>
          {/each}
        </ul>
      {/if}
      {#if group.kind === 'screen'}
        <p class="caption">A display used as a Fanous output reads not running (one that was an output from the start gets no number).</p>
      {/if}
      {#if group.list.length === 0 && (group.kind !== 'syphon' || unnumbered.length === 0)}
        <p class="caption">{group.kind === 'capture'
          ? 'No cameras or capture cards found. One connected to this Mac appears here with the lowest free number from 1; it keeps that number, also across engine restarts, until you forget it here.'
          : 'No Syphon servers running. When another app on this Mac starts one, it appears here without a number; Number gives it the lowest free number from 150, which it keeps, also across engine restarts, until you forget it here.'}</p>
      {:else if group.list.length > 0}
        <ul class="panel" aria-label={group.title}>
          {#each group.list as item (item.file)}
            {@const layer = openOn(item.file)}
            {@const caption = layer && item.running ? signalText(layer) : zeroCaption(item)}
            <li>
              <button class="list-row" class:dim={item.gone} aria-pressed={picked?.file === item.file} onclick={() => go('inputs', picked?.file === item.file ? '' : String(item.file), true)}>
                <span class="num mono">{item.file}</span>
                <span class="dot dot-{zeroDot(item)}" aria-hidden="true"></span>
                <span class="ellipsis grow" title={item.name}>{item.name}</span>
                {#if caption}<span class="caption">{caption}</span>{/if}
                {#each showing.get(`0/${item.file}`) ?? [] as on (on)}<span class="badge badge-accent">{on}</span>{/each}
              </button>
            </li>
          {/each}
        </ul>
      {/if}
    {/each}
    <div class="head"><h2>Audio inputs</h2></div>
    {#if audioInputs.length === 0}
      <p class="caption">No audio inputs found. An audio interface or microphone connected to this Mac appears here; LTC timecode comes in on one of its channels.</p>
    {:else}
      <ul class="panel" aria-label="Audio inputs">
        <!-- two identical USB devices share a name: keyed by place -->
        {#each audioInputs as input, i (i)}
          <li>
            <button class="list-row" aria-pressed={pickedAudio?.name === input.name} onclick={() => go('inputs', pickedAudio?.name === input.name ? '' : audioKey(input), true)}>
              <span class="num"></span>
              <span class="ellipsis grow" title={input.name}>{input.name}</span>
              <span class="caption">{plural(input.channels, 'channel')}{input.default ? ' · default' : ''}</span>
              {#if ltc?.device === input.name}<span class="badge badge-accent">Timecode (LTC, channel {ltc.channel + 1})</span>{/if}
            </button>
          </li>
        {/each}
      </ul>
    {/if}
  </section>

  <aside class="panel detail" aria-label="Selected input">
    {#if picked}
      {@const layer = openOn(picked.file)}
      {@const on = showing.get(`0/${picked.file}`) ?? []}
      <header class="phead"><h2 class="ellipsis" title={picked.name}>{picked.file} · {picked.name}</h2></header>
      {@const key = `${picked.kind}:${picked.file}`}
      {@const draft = numberDraft[key] ?? String(picked.file)}
      {@const to = draft.trim() === '' ? NaN : Number(draft)}
      {@const effect = renumberEffect(items, picked, to)}
      {@const range = picked.kind === 'generator' ? [0, 0] : ZERO_RANGES[picked.kind]}
      <dl class="kv">
        <dt>Kind</dt>
        <dd>{KIND[picked.kind]}</dd>
        <dt><label for="input-number">Number</label></dt>
        <dd>
          <form class="number" onsubmit={(e) => { e.preventDefault(); if (effect) void renumber(picked, to); }}>
            <input id="input-number" class="input mono" type="number" min={range[0]} max={range[1]} step="1" value={draft} disabled={authorizeLock !== undefined} title={authorizeLock}
              oninput={(e) => (numberDraft[key] = e.currentTarget.value)} />
            <button type="submit" class="btn" disabled={authorizeLock !== undefined || !effect || renumbering} title={authorizeLock ?? 'Layers and consoles select by number: after this, the number shows this input (undo takes it back)'}>Apply</button>
          </form>
          <div class="caption" role="status">{effect ? effect.text : `${range[0]}–${range[1]}`}</div>
        </dd>
        {#if model(picked)}
          <dt>Model</dt>
          <dd>{model(picked)}</dd>
        {/if}
        <dt>Status</dt>
        <dd class="status"><span class="dot dot-{zeroDot(picked)}" aria-hidden="true"></span>{zeroCaption(picked) ?? 'running'}</dd>
        <dt>Shown on</dt>
        <dd>{#each on as l (l)}<span class="badge badge-accent">{l}</span> {:else}no layer{/each}</dd>
        {#if layer}
          <dt>Signal</dt>
          <dd class="mono">{signalText(layer)}</dd>
          {#if layer.capture}
            <dt>Frames</dt>
            <dd class="mono">{layer.capture.frames} · {layer.capture.dropped} dropped · {layer.capture.outOfBuffers} out of buffers · {layer.capture.unusable} unusable</dd>
          {/if}
        {:else}
          <dt>Signal</dt>
          <dd class="muted">not open: no layer shows it</dd>
        {/if}
      </dl>
      {#if !picked.running && !picked.inUse}
        <div class="actions">
          <button class="btn" disabled={editLock !== undefined} title={editLock ?? (picked.kind === 'syphon' ? 'Free this number: a console cue on it then selects the next server you number (undo brings it back)' : `Free this number: a console cue on it then selects the next new ${NOUN[picked.kind]} (undo brings it back)`)}
            onclick={() => void forget(picked.kind, picked.file)}>Forget</button>
        </div>
      {/if}
    {:else if pickedAudio}
      {@const used = ltc?.device === pickedAudio.name}
      {@const live = app.live.timecode}
      {@const badge = timecodeBadge(live.state)}
      {@const channel = channelPick[pickedAudio.name] ?? (used ? ltc!.channel : 0)}
      <header class="phead"><h2 class="ellipsis" title={pickedAudio.name}>{pickedAudio.name}</h2></header>
      <dl class="kv">
        <dt>Kind</dt>
        <dd>Audio input{pickedAudio.default ? ' (system default)' : ''}</dd>
        <dt>Channels</dt>
        <dd class="mono">{pickedAudio.channels}</dd>
        <dt>Timecode</dt>
        {#if used}
          <dd>
            <div>LTC on channel {ltc!.channel + 1}</div>
            <div class="status"><span class="pill pill-{badge.tone}"><span class="dot"></span>{badge.label}</span> <span class="mono">{live.value}</span> <span class="caption">{live.rate}</span></div>
            <LevelMeter level={live.level} label="LTC level" none={ltcOn ? 'no audio' : 'timecode switched off'} />
          </dd>
        {:else}
          <dd class="muted">not used</dd>
        {/if}
      </dl>
      <div class="actions">
        <label class="field">
          <span>Channel</span>
          <select class="select" value={channel} disabled={editLock !== undefined} onchange={(e) => (channelPick[pickedAudio.name] = Number(e.currentTarget.value))}>
            {#each Array.from({ length: pickedAudio.channels }, (_, i) => i) as c (c)}<option value={c}>{c + 1}</option>{/each}
          </select>
        </label>
        <button class="btn" disabled={editLock !== undefined || (used && ltc!.channel === channel && tc.device === pickedAudio.name)} title={editLock ?? 'Set the timecode source to LTC on this device and channel (Show › Timecode has the rest; undo takes it back)'}
          onclick={() => useForTimecode(pickedAudio, channel)}>Use for timecode</button>
      </div>
    {:else}
      <p class="caption empty">Select an input to see its status. An input is opened only while a layer shows it: opening a camera just to look could take it from another app.</p>
    {/if}
  </aside>
</div>

<style>
  .cols { display: flex; gap: 16px; align-items: flex-start; }
  .list { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 8px; }
  .detail { flex: 0 0 360px; min-width: 0; position: sticky; top: 16px; }
  .head { display: flex; align-items: center; justify-content: space-between; gap: 12px; margin-top: 8px; }
  .head h2 { margin: 0; font-size: 15px; }
  ul { list-style: none; margin: 0; padding: 0; }
  .item { flex-wrap: wrap; gap: 8px 12px; padding: 8px 16px; }
  .item:last-child { border-bottom: 0; }
  .empty { margin: 0; padding: 8px 16px 12px; }
  .grow { flex: 1 1 140px; min-width: 0; }
  .num { flex: 0 0 3ch; text-align: right; }
  .list-row.dim { color: var(--text-3); }
  .status { display: flex; align-items: center; gap: 6px; }
  .actions { display: flex; flex-wrap: wrap; align-items: flex-end; gap: 8px; padding: 0 16px 16px; }
  .actions .select { min-width: 80px; }
  .number { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; }
  .number .input { width: 90px; }
  @media (max-width: 900px) {
    .cols { flex-direction: column; align-items: stretch; }
    .detail { flex-basis: auto; position: static; }
  }
</style>
