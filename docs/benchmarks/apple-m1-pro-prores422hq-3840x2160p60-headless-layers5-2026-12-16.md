# Benchmark: Apple M1 Pro, prores422hq_3840x2160p60.mov

- Date: 2026-12-16T13:44:07Z
- Machine: Apple M1 Pro, Apple M1 Pro, 32 GB, Version 27.3 (Build 26C62)
- Canvas 3840×2160 @ 60.0 fps, output: headless, frame latency 1, ring 8 frames/layer
- Window per step: 20.0 s (after 2 s warm-up); pass = 0 missed, 0 late, 0 texture misses, 0 stale frames

**Max layers without drops: 5**

| Layers | Frames | Missed | Late | Texture misses | Stale frames | CPU p50/p99/max ms | GPU p50/p99/max ms | Compositor mallocs | Result |
|---|---|---|---|---|---|---|---|---|---|
| 5 | 1265 | 0 | 0 | 0 | 0 | 0.19 / 0.51 / 0.73 | 9.91 / 12.07 / 12.28 | 5056 (4.00/tick) | pass |
