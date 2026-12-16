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

## Paired software-input probe on 8d12507

On an Apple M4 running macOS 26.5.2 (SDK 26.5, Odin dev-2026-12,
speed, validation and counters off), a depth-one pool drew the same
1920 × 1080 BGRA byte buffer with a 7744-byte row pitch. The extra
64 bytes per row force a pitched upload. Neither arm used IOSurface.
The baseline set the private test flag `faults.no_staging_reuse` and
the candidate used the normal pool. Each arm checked all 2,073,600
output pixels once before timing.

Each value below is the median of six per-round statistics, in ms.
Each round used 12 warmups followed by 120 samples per arm. The arm
order alternated between baseline clip, candidate clip, candidate
full, baseline full and the reverse on successive iterations. Completion
includes import, encoding, submission and waiting for GPU completion.

| Draw | Staging | Import median | GPU median | Completion median | Completion p95 |
| --- | --- | ---: | ---: | ---: | ---: |
| Clipped | Fresh | 2.765 | 0.567 | 4.486 | 47.618 |
| Clipped | Pooled | 0.802 | 0.400 | 2.120 | 8.925 |
| Full | Fresh | 2.799 | 0.707 | 4.671 | 46.845 |
| Full | Pooled | 0.797 | 0.544 | 2.268 | 21.285 |

The pooled arm reduced median completion in all six rounds for each
draw. Concurrent builds caused high tail latency. These measurements
do not establish a frame deadline, changing-frame correctness or a
benefit for Direct imports. The optimization workflow evaluates those
conditions separately.

To reconstruct this diagnostic on 8d12507, apply the following diff to
`pixel_buffer/benchmark_test.odin` in an isolated checkout. Run only
`test_benchmark_region` with `PIXEL_BUFFER_REGION_BENCH=true`,
`PIXEL_BUFFER_COUNTERS=false` and a single test thread.

Apply with `git apply --unidiff-zero`.

```diff
--- a/pixel_buffer/benchmark_test.odin
+++ b/pixel_buffer/benchmark_test.odin
@@ -319 +319,3 @@
-		src := make_surface_buffer(size.x, size.y)
+		backing: Bytes_Backing
+		src := make_bytes_buffer(&backing, size.x, size.y, size.x*4 + 64)
+		defer delete(backing.data)
@@ -322 +324 @@
-		defer faults.no_surface = false
+		defer faults.no_staging_reuse = false
@@ -326,3 +328,3 @@
-		regions := [4]^Region{&clip, &clip, &full, nil}
-		paths := [4]Path{.Direct, .Copy, .Direct, .Direct}
-		labels := [4]string{"clipped_direct", "clipped_copy", "full_region", "legacy"}
+		regions := [4]^Region{&clip, &clip, &full, &full}
+		paths := [4]Path{.Copy, .Copy, .Copy, .Copy}
+		labels := [4]string{"base_clip", "candidate_clip", "candidate_full", "base_full"}
@@ -330 +332 @@
-			faults.no_surface = paths[arm] == .Copy
+			faults.no_staging_reuse = arm == 0 || arm == 3
@@ -356 +358 @@
-		for round in 0 ..< 2 {
+		for round in 0 ..< 6 {
@@ -375 +377 @@
-						faults.no_surface = paths[arm] == .Copy
+						faults.no_staging_reuse = arm == 0 || arm == 3
```
