<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->
<script lang="ts">
  import { untrack } from 'svelte';
  import MediaIngestQueue from '../components/MediaIngestQueue.svelte';
  import MediaTile from '../components/MediaTile.svelte';
  import PolicyHint from '../components/PolicyHint.svelte';
  import { app, authHeaders, can, playOnLayer, post, programmerLock } from '../lib/state.svelte';
  import {
    activeSources,
    defaultFolder,
    displayName,
    filterItems,
    invalidCount,
    loadLibrary,
    send,
    type LibraryItem,
    type LibrarySnapshot,
  } from '../lib/media';
  import { folderZeroItems, layerNumbers, layersShowing, zeroCaption, zeroDot, zeroGroups } from '../lib/layers';
  import { lowestFree } from '../lib/outputs';
  import { lockTitle } from '../lib/show';
  import { SHOW_LOCKED } from '../lib/errors';
  import { plural } from '../lib/system';

  interface Upload {
    name: string;
    status: 'waiting' | 'uploading' | 'queued' | 'failed';
    error?: string;
  }

  let library = $state.raw<LibrarySnapshot | null>(null);
  let loads = $state(0);
  let notice = $state('');
  let rescanning = $state(false);
  let selectedFolder = $state<string | null>(null); // path: invalid folders have no number
  let selectedItem = $state<string | null>(null);
  let query = $state('');
  let uploads = $state<Upload[]>([]);
  let uploading = $state(false);
  let picker = $state<HTMLInputElement>(); // bound inside the {#if}: reactive, or svelte-check warns
  let latest = 0;
  let creating = $state(false);
  let newNumber = $state(1);
  let newName = $state('');

  /** Folder 0 (generators, capture devices and Syphon servers, B61, B73) is not a library folder; this stands for it in `selectedFolder`. */
  const ZERO = '#0';
  const isZero = $derived(selectedFolder === ZERO);
  /** absent from engines before B73 step 2: then no camera or display group */
  const capture = $derived(app.live.capture);
  // numbers, Forget and permissions of the live inputs are on the Inputs screen (DESIGN §12.1)
  const zeroItems = $derived(folderZeroItems(app.live.syphon?.servers, capture));
  let pickedZero = $state<number | null>(null);
  const pickedZeroItem = $derived(zeroItems.find((i) => i.file === pickedZero));
  const folders = $derived(library?.folders ?? []);
  const current = $derived(isZero ? undefined : (folders.find((f) => f.path === selectedFolder) ?? defaultFolder(folders)));
  const items = $derived(current?.items ?? []);
  const shown = $derived(filterItems(items, query));
  const invalid = $derived(invalidCount(items));
  const probing = $derived(folders.some((f) => f.items.some((i) => i.status === 'probing')));
  const inFlight = $derived(activeSources(app.live.ingest));
  /** New folder and Import…: programmer, and refused while the show is locked (B171) */
  const writeLock = $derived(programmerLock());
  const rescanLock = $derived(lockTitle('operator', can('operator'), false));
  const picked = $derived(shown.find((i) => i.path === selectedItem));
  const playable = $derived(picked !== undefined && picked.file !== null && current?.number != null && picked.status === 'playable');
  const layerList = $derived(layerNumbers(app.project.layerCount));
  const playLock = $derived(programmerLock());
  let playNote = $state('');

  async function play(n: number, folder: number, file: number, name: string) {
    const ok = await playOnLayer(n, folder, file);
    playNote = ok ? `Layer ${n} now ${folder === 0 ? 'shows' : 'plays'} ${folder} / ${file} · ${name}.` : '';
  }
  const canImport = $derived(current?.number != null);
  /** "folder/file" → the layers playing it, for the tile badge */
  const playing = $derived(layersShowing(app.live.layers));
  const nextFolderNumber = $derived(lowestFree(folders.flatMap((f) => f.number ?? [])) ?? 0);

  async function load() {
    const mine = ++latest;
    try {
      const snapshot = await loadLibrary();
      if (mine === latest) library = snapshot;
    } catch (error) {
      if (mine === latest) notice = `Cannot load the library: ${error instanceof Error ? error.message : String(error)}`;
    } finally {
      if (mine === latest) loads++;
    }
  }

  // Every rescan that changes the library (a file landed, Rescan pressed after a change) bumps scannedAt in the live document.
  $effect(() => {
    void app.live.library.scannedAt;
    untrack(() => void load());
  });

  // Metadata and thumbnails arrive after the scan; the engine stamps scannedAt once a batch of probes is done (B430). Poll
  // while anything is still probing: between batches, and while a file waits until it is no longer being written.
  $effect(() => {
    void loads;
    if (!probing) return;
    const timer = setTimeout(() => void load(), 2000);
    return () => clearTimeout(timer);
  });

  function startCreate() {
    newNumber = nextFolderNumber;
    newName = '';
    creating = true;
  }

  async function createFolder(event: SubmitEvent) {
    event.preventDefault();
    const error = await post('/api/library/folder', { number: newNumber, name: newName.trim() });
    if (error) {
      notice = `Cannot create the folder: ${error}`;
      return;
    }
    creating = false;
    await load();
    selectedFolder = folders.find((f) => f.number === newNumber)?.path ?? selectedFolder;
  }

  async function rescan() {
    rescanning = true;
    const error = await post('/api/library/rescan');
    if (error) notice = `Rescan failed: ${error}`;
    // the rescan runs 0.5 s later (B305); one that finds a change bumps scannedAt, which reloads. One that finds none
    // shows nothing, so the button stays busy until the rescan is surely done
    else await new Promise((resolve) => setTimeout(resolve, 1000));
    rescanning = false;
  }

  async function transcode(item: LibraryItem, codec: string, fps: number | null) {
    const body = { source: item.path, folder: current?.number, file: item.file, name: item.name, codec, ...(item.kind === 'sequence' ? { fps } : {}) };
    const error = await post('/api/ingest', body);
    if (error) notice = `Cannot transcode ${item.name}: ${error}`;
  }

  async function upload(event: Event) {
    const input = event.currentTarget as HTMLInputElement;
    const files = Array.from(input.files ?? []);
    input.value = ''; // the same file can be picked again
    const folder = current?.number;
    if (files.length === 0 || folder == null) return;
    uploading = true;
    uploads = files.map((file) => ({ name: file.name, status: 'waiting' }));
    for (const [index, file] of files.entries()) {
      // the show locked meanwhile: the engine would answer a large file "body too large" (B154), so say why here
      if (app.project.showLock) {
        uploads[index] = { name: file.name, status: 'failed', error: SHOW_LOCKED };
        continue;
      }
      uploads[index].status = 'uploading';
      const error = await send(`/api/upload/${folder}/${encodeURIComponent(file.name)}`, { method: 'PUT', body: file, headers: authHeaders() });
      uploads[index] = error ? { name: file.name, status: 'failed', error } : { name: file.name, status: 'queued' };
    }
    uploading = false;
  }
</script>

{#snippet playMenu(folder: number, file: number, name: string)}
  <select class="select" aria-label="Play on layer" disabled={playLock !== undefined || layerList.length === 0} title={playLock} value="" onchange={(e) => {
    const n = Number(e.currentTarget.value);
    e.currentTarget.value = '';
    if (n) void play(n, folder, file, name);
  }}>
    <option value="">Play on layer ▾</option>
    {#each layerList as n (n)}<option value={n}>Layer {n}</option>{/each}
  </select>
{/snippet}

<div class="media">
  {#if notice}
    <div class="banner banner-yellow" role="alert">
      <span class="dot dot-yellow"></span>
      <span>{notice}</span>
      <span class="spacer"></span>
      <button class="btn btn-ghost" onclick={() => (notice = '')}>Dismiss</button>
    </div>
  {/if}
  {#if library && !library.rootExists}
    <div class="banner banner-yellow" role="status">
      <span class="dot dot-yellow"></span>
      <span>The library root does not exist: <span class="mono">{library.root}</span></span>
    </div>
  {/if}

  <div class="cols">
    <aside class="panel lib" aria-labelledby="lib-title">
      <header>
        <div class="grow">
          <h2 id="lib-title">Library</h2>
          <div class="caption mono ellipsis" title={library?.root ?? app.live.library.root}>{library?.root ?? app.live.library.root}</div>
        </div>
        <button class="btn btn-icon" aria-label="Rescan" title={rescanLock ?? 'Rescan the library'} disabled={rescanning || rescanLock !== undefined} onclick={rescan}>
          <svg aria-hidden="true" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M23 4v6h-6M20.49 15a9 9 0 1 1-2.12-9.36L23 10" /></svg>
        </button>
      </header>
      {#if creating}
        <form class="create" onsubmit={createFolder}>
          <label class="field"><span>Number</span><input class="input mono" type="number" min="1" max="255" bind:value={newNumber} required /></label>
          <label class="field grow"><span>Name</span><input class="input" type="text" bind:value={newName} placeholder="Intro" required /></label>
          <div class="create-actions">
            <button type="button" class="btn btn-ghost" onclick={() => (creating = false)}>Cancel</button>
            <button type="submit" class="btn btn-primary">Create</button>
          </div>
        </form>
      {/if}
      <ul>
        <li>
          <button class="list-row" aria-pressed={isZero} onclick={() => (selectedFolder = ZERO)}>
            <span class="num mono">0</span>
            <span class="ellipsis grow">Built-in and live inputs</span>
            <span class="mono faint">{zeroItems.length}</span>
          </button>
        </li>
      </ul>
      {#if folders.length === 0}
        <p class="caption pad">{library ? 'No folders yet. Press New folder below to create the first one (the console addresses folders by number), then Import… to add files.' : 'Loading…'}</p>
      {:else}
        <ul>
          {#each folders as folder (folder.path)}
            {@const bad = invalidCount(folder.items)}
            <li>
              <button class="list-row" class:dim={folder.number === null} aria-pressed={folder.path === current?.path} onclick={() => (selectedFolder = folder.path)}>
                <span class="num mono">{folder.number ?? ''}</span>
                <span class="ellipsis grow" title={folder.name}>{displayName(folder.name, folder.number !== null)}</span>
                {#if bad > 0}<span class="badge badge-err">{bad} invalid</span>{/if}
                <span class="mono faint">{folder.items.length}</span>
              </button>
            </li>
          {/each}
        </ul>
      {/if}
      <div class="pad">
        <button class="btn" disabled={writeLock !== undefined || creating || nextFolderNumber === 0} title={writeLock} onclick={startCreate}>New folder</button>
      </div>
      <p class="caption pad">Folders 1–255 are addressable from the console. Names without a number prefix are listed but never resolved.</p>
    </aside>

    <section class="main" aria-label="Files">
      {#if isZero}
      <div class="toolbar">
        <div>
          <h1>0 · Built-in and live inputs</h1>
          <div class="caption">Drawn by the engine, the cameras, capture cards and displays of this Mac, and the Syphon servers of other apps. A console selects them as folder 0, file n. Their status, numbers and permissions are on the <a href="#/inputs">Inputs screen</a>.</div>
        </div>
      </div>
      {#if pickedZeroItem}
        <div class="panel playbar" role="group" aria-label="Selected item">
          <span class="ellipsis grow" title={pickedZeroItem.name}><strong>{pickedZeroItem.file}</strong> · {pickedZeroItem.name}</span>
          {@render playMenu(0, pickedZeroItem.file, pickedZeroItem.name)}
          {#if pickedZeroItem.kind !== 'generator'}<a href="#/inputs/{pickedZeroItem.file}">Status on Inputs</a>{/if}
        </div>
        <PolicyHint what="content put on a layer from here" />
        {#if playNote}<p class="caption" role="status">{playNote}</p>{/if}
      {/if}
      {#each zeroGroups(zeroItems, capture) as group (group.kind)}
        <h2 class="zero-title">{group.title}</h2>
        {#if group.list.length === 0}
          <p class="caption">{group.kind === 'capture'
            ? 'No cameras or capture cards found. One connected to this Mac appears here with the lowest free number from 1.'
            : 'No Syphon servers running. When another app on this Mac starts one, it appears here with the lowest free number from 150.'}</p>
        {:else}
          <ul class="panel zero" aria-label={group.title}>
            {#each group.list as item (item.file)}
              {@const on = playing.get(`0/${item.file}`) ?? []}
              <li>
                <button class="list-row" class:dim={item.gone} aria-pressed={pickedZero === item.file} onclick={() => (pickedZero = pickedZero === item.file ? null : item.file)}>
                  <span class="num mono">{item.file}</span>
                  {#if item.kind !== 'generator'}<span class="dot dot-{zeroDot(item)}" aria-hidden="true"></span>{/if}
                  <span class="ellipsis grow" title={item.name}>{item.name}</span>
                  {#if zeroCaption(item)}<span class="caption">{zeroCaption(item)}</span>{/if}
                  {#each on as layer (layer)}<span class="badge badge-accent">{layer}</span>{/each}
                </button>
              </li>
            {/each}
          </ul>
        {/if}
      {/each}
      {:else}
      <div class="toolbar">
        <div>
          <h1>{current ? (current.number === null ? current.name : `${current.number} · ${displayName(current.name, true)}`) : 'Media'}</h1>
          {#if current}
            <div class="caption">{plural(items.length, 'file')}{invalid > 0 ? ` · ${plural(invalid, 'invalid name')}` : ''}</div>
          {/if}
        </div>
        <span class="spacer"></span>
        <label class="search">
          <svg aria-hidden="true" width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M11 3a8 8 0 1 0 0 16 8 8 0 0 0 0-16zM21 21l-4.3-4.3" /></svg>
          <span class="sr">Search files</span>
          <input type="search" placeholder="Search files" autocomplete="off" bind:value={query} />
        </label>
        <button
          class="btn btn-primary"
          disabled={writeLock !== undefined || uploading || !canImport}
          title={writeLock ?? (!canImport ? 'Select a numbered folder to import into' : undefined)}
          onclick={() => picker?.click()}>{uploading ? 'Uploading…' : 'Import…'}</button
        >
        <input type="file" multiple hidden bind:this={picker} onchange={upload} />
      </div>

      {#if picked}
        <div class="panel playbar" role="group" aria-label="Selected file">
          <span class="ellipsis grow" title={picked.name}><strong>{picked.file ?? '—'}</strong> · {picked.name}</span>
          {#if playable}
            {@render playMenu(current!.number!, picked.file!, picked.name)}
          {:else}
            <span class="caption">{picked.status === 'needsTranscode' ? 'Transcode this file first to play it.' : 'This file cannot be played on a layer.'}</span>
          {/if}
        </div>
        {#if playable}<PolicyHint what="files put on a layer from here" />{/if}
        {#if playNote}<p class="caption" role="status">{playNote}</p>{/if}
      {/if}

      {#if uploads.length > 0}
        <ul class="uploads panel" aria-label="Uploads">
          {#each uploads as file, index (index)}
            <li>
              <span class="ellipsis grow" title={file.name}>{file.name}</span>
              <span class="mono" class:fail={file.status === 'failed'} class:run={file.status === 'uploading'}>{file.status}</span>
              {#if file.error}<span class="caption fail">{file.error}</span>{/if}
            </li>
          {/each}
          {#if !uploading}
            <li class="end"><button class="btn btn-ghost" onclick={() => (uploads = [])}>Clear</button></li>
          {/if}
        </ul>
      {/if}

      {#if !current}
        <p class="caption">{library ? 'Nothing to show.' : 'Loading the library…'}</p>
      {:else if shown.length === 0}
        <p class="caption">{items.length === 0 ? (canImport ? 'No files in this folder. Press Import… to add files, or copy them into the folder on disk; the list updates by itself.' : 'No files here. Select a numbered folder, then press Import….') : `No files match "${query.trim()}".`}</p>
      {:else}
        <div class="grid">
          {#each shown as item (item.path)}
            <MediaTile
              {item}
              selected={selectedItem === item.path}
              pending={inFlight.has(item.path)}
              onLayers={item.file === null ? [] : (playing.get(`${item.folder}/${item.file}`) ?? [])}
              onselect={() => (selectedItem = selectedItem === item.path ? null : item.path)}
              ontranscode={transcode}
            />
          {/each}
        </div>
      {/if}
      {/if}
    </section>
  </div>

  <MediaIngestQueue onfail={(message) => (notice = message)} />
</div>

<style>
  .media { display: flex; flex-direction: column; gap: 12px; min-width: 0; }
  .cols { display: flex; gap: 16px; align-items: flex-start; }
  .lib { flex: 0 0 250px; min-width: 0; }
  .main { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 12px; }
  .grow { flex: 1; min-width: 0; }
  .lib header { display: flex; align-items: center; gap: 12px; padding: 12px; border-bottom: 1px solid var(--line); }
  .lib ul { list-style: none; margin: 0; padding: 0; }
  .lib .pad { margin: 0; padding: 12px; }
  .num { flex: 0 0 3ch; text-align: right; }
  .create { display: flex; flex-wrap: wrap; align-items: flex-end; gap: 8px; padding: 12px; border-bottom: 1px solid var(--line); }
  .create .input { width: 100%; }
  .create .field:first-child { flex: 0 0 72px; }
  .create-actions { display: flex; gap: 8px; width: 100%; justify-content: flex-end; }
  .list-row.dim { color: var(--text-3); }
  .search { position: relative; display: flex; align-items: center; gap: 8px; min-height: var(--touch); padding: 0 12px; border-radius: var(--radius-control); border: 1px solid var(--line-strong); background: var(--surface-2); color: var(--text-3); }
  .search:focus-within { border-color: var(--accent); }
  .search input { flex: 1; min-width: 0; width: 200px; height: 40px; border: 0; background: transparent; color: var(--text-1); font-size: 15px; outline: none; }
  .sr { position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); white-space: nowrap; }
  .uploads { list-style: none; margin: 0; padding: 4px 12px; font-size: 13px; }
  .uploads li { display: flex; flex-wrap: wrap; align-items: center; gap: 4px 12px; min-height: 32px; }
  .uploads li.end { justify-content: flex-end; }
  .run { color: var(--accent); }
  .fail { color: var(--red); }
  .playbar { display: flex; flex-wrap: wrap; align-items: center; gap: 12px; padding: 8px 12px; }
  .playbar .select { min-width: 180px; }
  .zero-title { margin: 8px 0 0; font-size: 15px; }
  .zero { list-style: none; margin: 0; padding: 0; }
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(200px, 1fr)); gap: 12px; }
  @media (max-width: 900px) {
    .cols { flex-direction: column; align-items: stretch; }
    .lib { flex-basis: auto; }
    .search { flex: 1 1 200px; }
    .search input { width: 100%; }
  }
</style>
