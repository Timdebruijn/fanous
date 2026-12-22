<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->
<script lang="ts">
  import { app, cmd, programmerLock } from '../lib/state.svelte';
  import { deviceChoices, outputState } from '../lib/audio-output';

  // The Outputs screen's Audio tab (B4, DESIGN §12.1): the output device and the A/V offset, a machine setting (audio.set).
  const output = $derived(app.live.audio?.output ?? null);
  const devices = $derived(app.live.audio?.outputs ?? []);
  const locked = $derived(programmerLock() ?? (app.live.show.mode ? 'Leave show mode first' : undefined));

  // drafts: null = follow the engine
  let device = $state<string | null>(null);
  let offset = $state<string | null>(null);
  const changes = $derived.by(() => {
    if (!output) return {};
    const args: { device?: string | null; offsetMs?: number } = {};
    if (device !== null && (device || null) !== output.device) args.device = device || null;
    if (offset !== null && offset.trim() !== '' && Number(offset) !== output.offsetMs) args.offsetMs = Number(offset);
    return args;
  });
  const dirty = $derived(Object.keys(changes).length > 0);
  const offsetValid = $derived(offset === null || (offset.trim() !== '' && Number(offset) >= -200 && Number(offset) <= 200));
  async function apply(event: SubmitEvent) {
    event.preventDefault();
    if (!dirty || !offsetValid) return;
    if ((await cmd('audio.set', changes)) !== undefined) device = offset = null;
  }
</script>

<section class="panel" aria-labelledby="audio-title">
  <header class="phead">
    <h2 id="audio-title">Audio output</h2>
    <span class="caption">Where every layer's sound plays, in one stereo mix; a machine setting, not part of the project.</span>
  </header>
  {#if output}
    {const st = $derived(outputState(output, devices))}
    <p class="state tone-{st.tone}" role="status"><span class="dot dot-{st.tone}"></span>{st.text}</p>
    <form class="settings" onsubmit={apply}>
      <label class="field grow">
        <span class="caption">Device</span>
        <select class="select" aria-label="Audio output device" value={device ?? output.device ?? ''} disabled={locked !== undefined} title={locked} onchange={(e) => (device = e.currentTarget.value)}>
          {#each deviceChoices(devices, device || output.device) as c (c.value)}<option value={c.value}>{c.text}</option>{/each}
        </select>
      </label>
      <label class="field">
        <span class="caption">Offset (ms)</span>
        <input class="input mono" type="number" min="-200" max="200" step="1" aria-label="Audio offset in milliseconds" aria-invalid={!offsetValid} value={offset ?? output.offsetMs} disabled={locked !== undefined} title={locked} oninput={(e) => (offset = e.currentTarget.value)} />
      </label>
      <button type="submit" class="btn" disabled={locked !== undefined || !dirty || !offsetValid} title={locked}>Apply</button>
    </form>
    <p class="caption note">Offset: positive plays the sound later than the picture (a projector or LED processor that delays the picture), negative earlier; −200 to 200 ms, set after a clap check. The device's own latency is already taken off. A chosen device that is not connected plays nothing, never the Mac's speakers instead, and readiness says so. Apply switches at once (a short dropout); refused in show mode.</p>
  {:else}
    <p class="caption note">Audio plays with the outputs: nothing is rendering on this machine.</p>
  {/if}
</section>

<style>
  .state { display: flex; align-items: center; gap: 8px; margin: 0; padding: 0 16px 12px; }
  .tone-red { color: var(--red); }
  .settings { display: flex; flex-wrap: wrap; align-items: flex-end; gap: 8px 12px; padding: 0 16px; }
  .field { display: flex; flex-direction: column; gap: 4px; }
  .field .input[type='number'] { width: 110px; }
  .grow { flex: 1 1 260px; }
  .grow .select { width: 100%; }
  .note { padding: 8px 16px 16px; }
</style>
