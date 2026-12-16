# Apple M4 pixel import experiment, 2026-12-16

A local diagnostic variant of 5a1a80b exercised the Gekko region renderer on macOS 26.5.2 with SDK 26.5, Odin dev-2026-12 at speed, counters, tracking and Metal validation off. Each round alternated arm order on successive frames, warmed up for 12 frames per arm and measured 120 frames per arm at depth one. Six rounds across three processes used the same 1920×1080 BGRA IOSurface with 7680-byte pitch and a clipped 1600×900 draw. The three copy arms forced the fallback on that same source. A separate validation run passed. One extra process overlapped validation and was excluded.

Values in ms are medians of six round statistics. Completion includes acquire, encode, submit, waiting for GPU completion and polling. GPU time is a subset of completion time.

| Import strategy | Acquire median | GPU median | Completion median | Completion p95 |
| --- | ---: | ---: | ---: | ---: |
| Direct IOSurface | 0.034 | 0.418 | 1.272 | 17.181 |
| Fresh tiled texture | 2.841 | 0.674 | 4.704 | 97.891 |
| Reused tiled texture | 1.835 | 0.401 | 3.224 | 47.187 |
| Reused shared buffer with linear texture view | 0.850 | 0.408 | 2.188 | 27.700 |

The linear arm won all six paired comparisons against fresh tiled uploads. The machine was under heavy concurrent build load (load average above 140 during repeats). The tail is too variable for a frame budget claim. Each process checked every pixel of each arm before timing. The fixed-pattern probe cannot detect stale writes on subsequent frames. Neon independently measured a 4.792 to 2.262 ms change on tightly packed 1080p and 5.286 to 2.462 ms with a 7744-byte source pitch in its 300-frame design probe.

## Conditions for integration

Preserve Direct. Restrict the linear exception to pool-owned validated buffers. Keep rejecting external buffer-backed targets. Two absent root resources must never count as a shared resource. Comparing roots without a non-null guard broke the Direct readback in this probe. Require changing-frame readbacks, genuine software inputs, aligned and padded rows, rollback, memory bounds, and independent retirement tests before enabling reuse. The diagnostic used a single idle buffer per copy strategy and a tightly packed bulk copy. Production acceptance remains with the import optimization workflow.
