<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->
<script lang="ts">
  import { app, can, post } from '../lib/state.svelte';
  import { LOCKED_TITLE } from '../lib/patch-screen';
  import { basename, describeCodec, displayPath, describeJobState, isActive, orderJobs, pathTail, queueSummary } from '../lib/media';

  let { onfail }: { onfail: (message: string) => void } = $props();

  const jobs = $derived(orderJobs(app.live.ingest));
  const summary = $derived(queueSummary(app.live.ingest));
  const locked = $derived(!can('programmer'));

  async function act(id: string, action: 'cancel' | 'remove') {
    const error = await post(`/api/ingest/${encodeURIComponent(id)}/${action}`);
    if (error) onfail(`Could not ${action} the job: ${error}`);
  }
</script>

<section class="panel queue" aria-labelledby="queue-title">
  <header class="toolbar">
    <div>
      <h2 id="queue-title">Ingest queue</h2>
      <div class="caption">{summary.running} running · {summary.queued} queued · yields when the show needs the CPU</div>
    </div>
  </header>
  {#if jobs.length === 0}
    <p class="caption empty">Nothing queued. Import a file or transcode one from the library.</p>
  {:else}
    <ul>
      {#each jobs as job (job.id)}
        {const state = $derived(describeJobState(job.state))}
        {const percent = $derived(Math.round(state.progress * 100))}
        {const source = $derived(displayPath(job.source))}
        {const destination = $derived(displayPath(job.destination))}
        <li class="job">
          <div class="who">
            <div class="ellipsis" title={source}>{basename(source)}</div>
            <div class="caption mono ellipsis" title={destination}>{pathTail(destination)}</div>
          </div>
          <span class="badge badge-outline">{describeCodec(job.kind)}</span>
          <span class={['state', { run: state.label === 'transcoding', fail: state.label === 'failed' }]}>
            {state.label}{#if state.label === 'transcoding'}<span class="mono pct">{percent}%</span>{/if}
          </span>
          <span class="bar" role="progressbar" aria-label="Progress of {basename(source)}" aria-valuemin="0" aria-valuemax="100" aria-valuenow={percent}>
            <span style:width="{percent}%"></span>
          </span>
          {#if isActive(state.label)}
            <button class="btn" disabled={locked} title={locked ? LOCKED_TITLE : undefined} onclick={() => act(job.id, 'cancel')}>Cancel</button>
          {:else}
            <button class="btn" disabled={locked} title={locked ? LOCKED_TITLE : undefined} onclick={() => act(job.id, 'remove')}>Remove</button>
          {/if}
          {#if state.error}<div class="error">{state.error}</div>{/if}
          {#if job.note}<div class="note">{job.note}</div>{/if}
        </li>
      {/each}
    </ul>
  {/if}
</section>

<style>
  .queue > header { padding: 12px 16px; }
  ul { list-style: none; margin: 0; padding: 0; }
  .empty { margin: 0; padding: 12px 16px 16px; }
  .job { display: flex; flex-wrap: wrap; align-items: center; gap: 8px 16px; padding: 8px 16px; border-top: 1px solid var(--line); }
  .who { flex: 1 1 220px; min-width: 0; }
  .state { flex: 0 0 120px; color: var(--text-2); }
  .state.run { color: var(--accent); }
  .pct { margin-left: 8px; }
  .state.fail { color: var(--red); font-weight: 500; }
  .bar { flex: 0 0 140px; }
  .error { flex-basis: 100%; color: var(--red); font-size: 13px; overflow-wrap: anywhere; user-select: text; }
  .note { flex-basis: 100%; color: var(--text-2); font-size: 13px; overflow-wrap: anywhere; user-select: text; }
</style>
