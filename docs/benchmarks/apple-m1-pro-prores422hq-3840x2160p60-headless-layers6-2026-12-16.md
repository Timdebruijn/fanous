# Benchmark: Apple M1 Pro, prores422hq_3840x2160p60.mov

- Date: 2026-12-16T13:43:43Z
- Machine: Apple M1 Pro, Apple M1 Pro, 32 GB, Version 27.3 (Build 26C62)
- Canvas 3840×2160 @ 60.0 fps, output: headless, frame latency 1, ring 8 frames/layer
- Window per step: 20.0 s (after 2 s warm-up); pass = 0 missed, 0 late, 0 texture misses, 0 stale frames

**Max layers without drops: 6**

| Layers | Frames | Missed | Late | Texture misses | Stale frames | CPU p50/p99/max ms | GPU p50/p99/max ms | Compositor mallocs | Result |
|---|---|---|---|---|---|---|---|---|---|
| 6 | 1207 | 0 | 0 | 0 | 0 | 0.21 / 0.24 / 0.27 | 10.60 / 14.43 / 14.53 | 4824 (4.00/tick) | pass |
