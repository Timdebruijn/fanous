<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->
<script lang="ts">
  import { clampPoint, handles, maskHandle, maskOutline, outlines, toolPath, type MapPoint, type MapperMode, type MaskPoint, type MaskTool, type OutputConfig } from '../lib/outputs';
  import { fromScreen, toScreen, warpedOutline } from '../lib/warp';

  // Handles over the output preview (DESIGN.md §12.3): corner pin, mesh points, slice quads or a mask path.
  // Pointer Events everywhere, 44 px hit targets, arrow keys nudge the selection by one output pixel (Shift: ten),
  // Tab / Shift+Tab step to the next / previous point, Escape lets go (so Tab leaves the editor again). Drags go out
  // as (JSON pointer, point) at most every 120 ms and on release; a tap without a move sends nothing.
  // Mask mode: a subtract mask's outline is dashed and its points hollow; the selected point shows its Bézier handles,
  // and a press takes the nearest of them or the point under it (a short handle lies inside its point's hit circle);
  // a double-tap on a point toggles corner ↔ smooth; a drag tool (Rectangle, Ellipse, Freehand) takes one drag of one
  // pointer on the picture and hands its path over on release.
  // Slice, mask and mesh points are stored before the warp but the preview shows the warped picture, so handles are
  // drawn through the warp (lib/warp.ts) and the pointer is mapped back through its inverse.
  let {
    output,
    mode,
    sliceIndex,
    size,
    selected = $bindable(null),
    marked = [],
    onchange,
    onnudge,
    onstep,
    addMode = false,
    draft = null,
    onadd,
    onremove,
    tool = null,
    ondraw,
    ontoggle,
  }: {
    output: OutputConfig;
    mode: MapperMode;
    sliceIndex: number;
    /** output size in pixels: nudge steps and the aspect ratio of the overlay */
    size: { w: number; h: number };
    selected: string | null;
    /** further selected points (a row, an edge…), drawn like the selected one */
    marked?: string[];
    onchange: (path: string, point: MapPoint) => void;
    /** arrow keys, in output pixels: the screen moves the selection */
    onnudge: (dx: number, dy: number) => void;
    /** Tab (+1) and Shift+Tab (−1) */
    onstep: (dir: 1 | -1) => void;
    /** mask mode: taps on the picture add points (stored, pre-warp coordinates); double-click always does */
    addMode?: boolean;
    /** a mask being drawn corner by corner, before it has three points */
    draft?: MapPoint[] | null;
    onadd?: (point: MapPoint) => void;
    onremove?: (path: string) => void;
    /** mask mode: the drag tool waiting for its drag */
    tool?: MaskTool | null;
    ondraw?: (path: MaskPoint[]) => void;
    /** mask mode: a double-tap on a point (or one of its handles) */
    ontoggle?: (path: string) => void;
  } = $props();

  const W = 1000;
  const H = $derived(Math.round((W * size.h) / size.w));
  const points = $derived(handles(output, mode, sliceIndex));
  const markedSet = $derived(new Set(marked));
  const lines = $derived(
    outlines(output, mode, sliceIndex).map((line) => ({
      group: line.group,
      subtract: line.subtract,
      closed: mode !== 'mesh',
      points: mode === 'mesh' ? line.points.map((p) => toScreen(output, mode, p)) : warpedOutline(output, mode, line.points, true),
    })),
  );
  /** an SVG polyline's points in viewBox units, back to the first for a closed one */
  const svgPoints = (pts: MapPoint[], closed = false) => [...pts, ...(closed && pts[0] ? [pts[0]] : [])].map((p) => `${p.x * W},${p.y * H}`).join(' ');
  /** while dragging, the handle follows the pointer before the engine echoes the patch */
  let dragging = $state<{ path: string; point: MapPoint; moved: boolean } | null>(null);
  let svg: SVGSVGElement | undefined = $state();
  let lastSent = 0;
  /** a drag tool's stroke: its pointer and its points in stored coordinates (not state: it grows on every move); the
   *  preview is the polyline's points, a move adds one, so a long stroke costs no more per move than a short one */
  let stroke: { id: number; points: MapPoint[] } | null = null;
  let drawn = $state('');
  // the tool going (Cancel, the lock) mid-drag ends the stroke: no preview is left behind
  $effect(() => {
    void tool;
    stroke = null;
    drawn = '';
  });
  let lastTap = { path: '', at: 0 };
  /** the point whose Bézier handles show: the selected point's, also while one of its handles is selected */
  const pointOf = (path: string) => path.replace(/\/(in|out)$/, '');
  const knobsOf = $derived(selected ? pointOf(selected) : null);
  const isKnob = (path: string) => !!maskHandle(path)?.side;
  const knobs = $derived(points.filter((h) => isKnob(h.path) && pointOf(h.path) === knobsOf));
  const subtract = (path: string) => {
    const h = maskHandle(path);
    return !!h && output.slices[h.slice]?.masks?.[h.mask]?.mode === 'subtract';
  };

  function shown(h: { path: string; point: MapPoint }): MapPoint {
    if (dragging?.path === h.path) return toScreen(output, mode, dragging.point);
    // a Bézier handle goes with its point while that is dragged
    const base = dragging && isKnob(h.path) && pointOf(h.path) === dragging.path ? points.find((q) => q.path === dragging!.path)?.point : undefined;
    return toScreen(output, mode, base ? { x: h.point.x + dragging!.point.x - base.x, y: h.point.y + dragging!.point.y - base.y } : h.point);
  }

  /** the pointer on the picture, 0…1; clamped to it unless `free` */
  function onScreen(event: MouseEvent, free = false): MapPoint {
    const rect = svg!.getBoundingClientRect();
    const p = { x: (event.clientX - rect.left) / rect.width, y: (event.clientY - rect.top) / rect.height };
    return free ? p : clampPoint(p);
  }

  /** the pointer in stored coordinates, on the output; a Bézier handle (`free`) may go past its edge */
  function toPoint(event: PointerEvent, free = false): MapPoint {
    const p = fromScreen(output, mode, onScreen(event, free));
    return free ? p : clampPoint(p);
  }

  function down(event: PointerEvent, hit: string) {
    if (tool) return;  // the drag draws a shape
    // the nearest of the shown Bézier handles takes the press when it is nearer than the handle hit (drawn on top)
    const at = onScreen(event);
    const far = (h: { path: string; point: MapPoint }) => Math.hypot((shown(h).x - at.x) * W, (shown(h).y - at.y) * H);
    const path = [...points.filter((h) => h.path === hit), ...knobs].sort((a, b) => far(a) - far(b))[0]?.path ?? hit;
    (event.currentTarget as Element).setPointerCapture(event.pointerId);
    selected = path;
    // a second tap on the same point within 350 ms: a double-tap, which works by touch too (no dblclick there); not on
    // a Bézier handle, whose point would lose the handle being moved
    if (ontoggle && !isKnob(path) && lastTap.path === path && event.timeStamp - lastTap.at < 350) {
      lastTap = { path: '', at: 0 };
      ontoggle(path);
      return;
    }
    lastTap = { path, at: event.timeStamp };
    dragging = { path, point: toPoint(event, isKnob(path)), moved: false };
  }

  function move(event: PointerEvent) {
    if (stroke?.id === event.pointerId && tool) {
      const p = toPoint(event);
      stroke.points.push(p);
      if (tool === 'freehand') drawn += ` ${svgPoints([onScreen(event)])}`;
      else drawn = svgPoints(warpedOutline(output, mode, maskOutline(toolPath(tool, [stroke.points[0]!, p], size) ?? []), true), true);
    }
    if (!dragging) return;
    dragging = { path: dragging.path, point: toPoint(event, isKnob(dragging.path)), moved: true };
    const now = performance.now();
    if (now - lastSent > 120) {
      lastSent = now;
      onchange(dragging.path, dragging.point);
    }
  }

  function up(event: PointerEvent) {
    if (stroke?.id === event.pointerId) {
      const path = tool && event.type === 'pointerup' ? toolPath(tool, [...stroke.points, toPoint(event)], size) : null;
      stroke = null;
      drawn = '';
      if (path) ondraw?.(path);
    }
    if (!dragging) return;
    const final = { path: dragging.path, point: toPoint(event, isKnob(dragging.path)), moved: dragging.moved };
    dragging = null;
    if (final.moved) onchange(final.path, final.point);
  }

  /** a tap on the picture itself (not on a handle), or the start of a drag tool's drag anywhere on it (one pointer: a
   *  second finger or a palm meanwhile is ignored) */
  function background(event: PointerEvent) {
    if (mode !== 'mask' || stroke) return;
    if (tool && ondraw) {
      event.preventDefault();
      svg!.setPointerCapture(event.pointerId);
      stroke = { id: event.pointerId, points: [toPoint(event)] };
      drawn = svgPoints([onScreen(event)]);
      return;
    }
    if ((event.target as Element).closest('.handle') || !onadd || !(addMode || draft)) return;
    event.preventDefault();
    onadd(toPoint(event));
  }

  function doubleClick(event: MouseEvent) {
    if ((event.target as Element).closest('.handle') || mode !== 'mask' || !onadd || draft || tool) return;
    onadd(fromScreen(output, mode, onScreen(event)));
  }

  function key(event: KeyboardEvent) {
    if ((event.key === 'Backspace' || event.key === 'Delete') && selected && mode === 'mask' && onremove) {
      event.preventDefault();
      onremove(selected);
      return;
    }
    if (!selected || !points.some((h) => h.path === selected)) return;
    if (event.key === 'Tab' || event.key === 'Escape') {
      event.preventDefault();
      if (event.key === 'Tab') onstep(event.shiftKey ? -1 : 1);
      else selected = null;
      return;
    }
    const step = event.shiftKey ? 10 : 1;
    const delta: Record<string, [number, number]> = { ArrowLeft: [-step, 0], ArrowRight: [step, 0], ArrowUp: [0, -step], ArrowDown: [0, step] };
    const d = delta[event.key];
    if (!d) return;
    event.preventDefault();
    onnudge(d[0], d[1]);
  }

  // the app.css tokens, so they go in style: (CSS) rather than the fill/stroke attributes
  const colours = ['var(--accent)', 'var(--green)', 'var(--yellow)', 'var(--red)', 'var(--text-2)'];
</script>

<!-- role="application" is the ARIA role for a focusable widget that handles its own keys; Svelte counts it as non-interactive -->
<!-- svelte-ignore a11y_no_noninteractive_tabindex, a11y_no_noninteractive_element_interactions -->
<svg bind:this={svg} class={['mapper', { adding: mode === 'mask' && (addMode || draft || tool) }]} viewBox="0 0 {W} {H}" role="application" aria-label="Mapping editor: drag the handles, arrow keys nudge the selected point, Tab steps to the next one, Escape lets go so Tab leaves" tabindex="0" onkeydown={key} onpointerdown={background} ondblclick={doubleClick} onpointermove={move} onpointerup={up} onpointercancel={up}>
  {#if draft && draft.length > 0}
    {const pts = $derived(draft.map((p) => toScreen(output, mode, p)))}
    <polyline class="draft" points={svgPoints(pts)} fill="none" style:stroke="var(--yellow)" stroke-width="2" stroke-dasharray="6 4" vector-effect="non-scaling-stroke" />
    {#each pts as p, i (i)}<circle cx={p.x * W} cy={p.y * H} r="10" style:fill="var(--yellow)" style:stroke="var(--ground)" stroke-width="3" vector-effect="non-scaling-stroke" />{/each}
  {/if}
  {#each lines as line, i (i)}
    <polyline
      points={svgPoints(line.points, line.closed)}
      style:fill={mode !== 'mask' ? 'none' : `color-mix(in srgb, ${line.subtract ? 'var(--red)' : 'var(--accent)'} 12%, transparent)`}
      style:stroke={colours[line.group % colours.length]}
      stroke-width="2"
      stroke-dasharray={line.subtract ? '8 6' : undefined}
      vector-effect="non-scaling-stroke"
      opacity={mode === 'mesh' ? 0.5 : 0.9}
    />
  {/each}
  {#if drawn}
    <polyline class="draft" points={drawn} fill="none" style:stroke="var(--yellow)" stroke-width="2" stroke-dasharray="6 4" vector-effect="non-scaling-stroke" />
  {/if}
  {#each knobs as h (h.path)}
    {const p = $derived(shown(h))}
    {const at = $derived(shown(points.find((q) => q.path === knobsOf) ?? h))}
    <line x1={at.x * W} y1={at.y * H} x2={p.x * W} y2={p.y * H} style:stroke="var(--text-1)" stroke-width="1.5" vector-effect="non-scaling-stroke" />
    <g class={['handle', { sel: selected === h.path }]} onpointerdown={(e) => down(e, h.path)} role="button" aria-label={h.path} tabindex="-1">
      <circle cx={p.x * W} cy={p.y * H} r="36" fill="transparent" />
      <circle cx={p.x * W} cy={p.y * H} r="7" style:fill={selected === h.path ? 'var(--text-1)' : colours[h.group % colours.length]} style:stroke={selected === h.path ? 'var(--accent)' : 'var(--ground)'} stroke-width="2" vector-effect="non-scaling-stroke" />
    </g>
  {/each}
  {#each points.filter((h) => !isKnob(h.path)) as h (h.path)}
    {const p = $derived(shown(h))}
    {const sel = $derived(selected === h.path || markedSet.has(h.path))}
    {const colour = $derived(colours[h.group % colours.length])}
    <g class={['handle', { sel }]} onpointerdown={(e) => down(e, h.path)} role="button" aria-label={h.path} tabindex="-1">
      <circle cx={p.x * W} cy={p.y * H} r="36" fill="transparent" />
      <!-- a subtract mask's points are rings in the colour, an add mask's (and every other) filled -->
      <circle cx={p.x * W} cy={p.y * H} r={mode === 'mesh' ? 9 : 12} style:fill={sel ? 'var(--text-1)' : subtract(h.path) ? 'var(--ground)' : colour} style:stroke={sel ? 'var(--accent)' : subtract(h.path) ? colour : 'var(--ground)'} stroke-width="3" vector-effect="non-scaling-stroke" />
    </g>
  {/each}
</svg>

<style>
  .mapper { position: absolute; inset: 0; width: 100%; height: 100%; touch-action: none; outline: none; cursor: default; }
  .mapper:focus-visible { outline: 2px solid var(--accent); }
  .mapper.adding { cursor: crosshair; }
  .handle { cursor: grab; }
  .handle:active { cursor: grabbing; }
</style>
