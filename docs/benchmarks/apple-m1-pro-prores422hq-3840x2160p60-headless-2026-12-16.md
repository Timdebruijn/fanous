# Benchmark: Apple M1 Pro, prores422hq_3840x2160p60.mov

- Date: 2026-12-16T12:36:41Z
- Machine: Apple M1 Pro, Apple M1 Pro, 32 GB, Version 27.3 (Build 26C62)
- Canvas 3840×2160 @ 60.0 fps, output: headless, frame latency 1, ring 8 frames/layer
- Window per step: 20.0 s (after 2 s warm-up); pass = 0 missed, 0 late, 0 texture misses, 0 stale frames

**Max layers without drops: 5**

| Layers | Frames | Missed | Late | Texture misses | Stale frames | CPU p50/p99/max ms | GPU p50/p99/max ms | Compositor mallocs | Result |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 1230 | 0 | 0 | 0 | 0 | 0.40 / 0.99 / 2.48 | 2.52 / 2.57 / 3.46 | 4916 (4.00/tick) | pass |
| 2 | 1231 | 0 | 0 | 0 | 0 | 0.44 / 1.02 / 1.42 | 3.01 / 4.97 / 5.00 | 4920 (4.00/tick) | pass |
| 3 | 1205 | 0 | 0 | 0 | 0 | 0.44 / 0.90 / 3.80 | 4.89 / 7.29 / 7.35 | 4816 (4.00/tick) | pass |
| 4 | 1256 | 0 | 0 | 0 | 0 | 0.43 / 0.81 / 1.93 | 5.70 / 9.32 / 9.70 | 5020 (4.00/tick) | pass |
| 5 | 1216 | 0 | 0 | 0 | 0 | 0.23 / 0.73 / 1.36 | 9.05 / 12.08 / 12.32 | 4860 (4.00/tick) | pass |
| 6 | 1241 | 0 | 131 | 0 | 0 | 0.23 / 0.74 / 2.17 | 10.01 / 14.37 / 14.45 | 5007 (4.03/tick) | fail |
