# Benchmark: Apple M1 Pro, hapq_3840x2160p60.mov

- Date: 2026-12-16T12:39:00Z
- Machine: Apple M1 Pro, Apple M1 Pro, 32 GB, Version 27.3 (Build 26C62)
- Canvas 3840×2160 @ 60.0 fps, output: headless, frame latency 1, ring 8 frames/layer
- Window per step: 20.0 s (after 2 s warm-up); pass = 0 missed, 0 late, 0 texture misses, 0 stale frames

**Max layers without drops: 5**

| Layers | Frames | Missed | Late | Texture misses | Stale frames | CPU p50/p99/max ms | GPU p50/p99/max ms | Compositor mallocs | Result |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 1206 | 0 | 0 | 0 | 0 | 0.15 / 0.49 / 1.08 | 2.37 / 2.43 / 2.69 | 4820 (4.00/tick) | pass |
| 2 | 1230 | 0 | 0 | 0 | 0 | 0.14 / 0.56 / 1.03 | 2.85 / 4.68 / 4.89 | 4920 (4.00/tick) | pass |
| 3 | 1257 | 0 | 0 | 0 | 0 | 0.11 / 0.34 / 0.86 | 4.82 / 6.94 / 7.07 | 5024 (4.00/tick) | pass |
| 4 | 1207 | 0 | 0 | 0 | 0 | 0.10 / 0.14 / 0.22 | 5.17 / 8.49 / 8.54 | 4824 (4.00/tick) | pass |
| 5 | 1235 | 0 | 0 | 0 | 0 | 0.10 / 0.19 / 0.21 | 7.36 / 10.93 / 12.73 | 4936 (4.00/tick) | pass |
| 6 | 1237 | 0 | 37 | 0 | 0 | 0.10 / 0.12 / 0.21 | 8.64 / 15.10 / 15.45 | 4944 (4.00/tick) | fail |
