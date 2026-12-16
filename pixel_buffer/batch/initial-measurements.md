# Ordered video layers on Apple M4

This initial run did **not** clear the latency thresholds in [the batch design](design.md).
For Direct with two layers the 95th percentile of full-frame time rose by
15.2%. Copy with eight layers had a p95 over three times its median in
both arms. The host was running several other test suites, with a load
average above 40. Rerun on an idle host before adopting the new path.

The test used macOS 26.5.2, SDK 26.5 and Odin dev-2026-12. Each frame used
one 1920×1080 target and 1280×720 BGRA sources. The two arms alternated
order. After 12 warmup pairs each configuration ran 6 rounds of 60 pairs.
The speed build disabled Metal validation, counters and memory tracking.
Times below are microseconds. Each cell shows sequential then batched.
Full-frame time includes acquisition, encoding, submission, waiting for
GPU completion and polling. The p95 uses the nearest rank.

| Path | Layers | Encode median | Full frame median | Full frame p95 |
|---|---:|---:|---:|---:|
| Direct | 1 | 23.4 → 24.1 | 510.4 → 508.2 | 673.4 → 611.2 |
| Direct | 2 | 50.3 → 35.9 | 838.7 → 798.5 | 1143.2 → 1317.2 |
| Direct | 4 | 83.3 → 46.0 | 1376.0 → 1309.5 | 2731.5 → 1932.0 |
| Direct | 8 | 125.5 → 44.0 | 1794.8 → 1581.1 | 3095.0 → 2684.0 |
| Copy | 1 | 36.2 → 36.4 | 1098.1 → 1096.9 | 1609.0 → 1623.5 |
| Copy | 2 | 55.0 → 40.2 | 1664.6 → 1625.5 | 2310.8 → 2559.9 |
| Copy | 4 | 80.1 → 43.6 | 2732.9 → 2621.6 | 4189.4 → 3894.0 |
| Copy | 8 | 128.7 → 50.0 | 4807.0 → 4608.5 | 16474.1 → 15096.1 |

All eight configurations returned equal target bytes in both builds.
With Metal validation and counters enabled, all 96 round records showed
one commit per frame. For eight layers the number of encoders and pipeline
binds per frame fell from eight to one. Draws and retained commands stayed
at eight per frame. Copy still uploaded 29,491,200 bytes per eight-layer
frame. Batching leaves the transfer cost in place.

To repeat the comparison, use the two test_benchmark_batch builds in the
design. The benchmark is opt-in. A successful Odin test verifies execution
and accounting. Adoption also requires the separate timing and memory checks.

## Follow-up on two Direct layers

Three additional speed runs under concurrent load used the same executable.
The following p95 values use linear interpolation in check_benchmark.py.
GPU intervals come from the Metal command timestamps. Full-frame intervals
also include time outside the GPU. Times are microseconds.

| Run | Encode p95 | GPU p95 | Full frame p95 |
|---|---:|---:|---:|
| 1 | 51.39 → 35.29 | 353.34 → 323.86 | 910.63 → 874.72 |
| 2 | 49.89 → 34.71 | 225.22 → 175.85 | 926.67 → 854.01 |
| 3 | 48.48 → 35.29 | 221.93 → 167.12 | 926.97 → 792.05 |

The initial increase in full-frame p95 did not repeat for Direct with two
layers. All three runs still failed the overall adoption criteria. In
particular, all three exceeded the 15% paired tail limit for commit and
wait on Direct with one layer and Copy with one and two layers.

Run the following diagnostic from the repository root to estimate timing
variation with identical rendering in both timed arms.

~~~sh
mise exec -- python -B pixel_buffer/batch/diagnose_pairing.py
~~~

The diagnostic copies the benchmark under .raven, sends both timed arms
through draw_region, then runs the same binary three times. It leaves the
warmup and parity checks intact. Only the timed dispatch changes. For
Direct with two layers the p95 of paired full-frame differences divided
by the reference p95 was 16.6%, 56.9% and 29.6% in these control runs.
Differences this large can occur when the two timed paths are identical.
These measurements neither isolate the cause nor establish that the batch
path is safe to adopt. The control cannot authorize a release.

## Rechecking the integrated run on 2026-12-16

A verifier revision changed paired-frame tail limits into round-level
comparisons. Its ADOPT verdict is invalid. Replaying the same saved speed
samples with the design's original limits finds eight threshold breaches
on the Copy path. The overall result is INCONCLUSIVE because Direct with
one layer exceeded the noise limit for commit and wait (sequential p95 /
median 3.085, limit 3.0). Noise does not suppress the individual failures.

| Layers | Metric | Observed (µs) | Limit (µs) |
| ---: | --- | ---: | ---: |
| 1 | Paired encode p95 | 13.848 | 10.000 |
| 1 | Paired commit and wait p95 | 244.712 | 148.202 |
| 1 | Paired completion p95 | 364.777 | 235.853 |
| 4 | Pooled commit and wait p95 | 1958.160 | 1938.601 |
| 4 | Paired commit and wait p95 | 323.926 | 252.861 |
| 4 | Paired completion p95 | 766.340 | 613.067 |
| 8 | Paired commit and wait p95 | 1125.245 | 718.297 |
| 8 | Paired completion p95 | 2347.174 | 1736.087 |

Per-round statistics remain diagnostic. The verifier tests now include
equal tail distributions with spikes on different frames and a pooled
regression concentrated in one round. Either must prevent adoption.

## Target metadata reuse experiment

The second integrated run on 2026-12-16 also returned INCONCLUSIVE.
The candidate reads the target resource and surface identity once per
batch. The benchmark releases parity readbacks before warmup and uses
one test worker. Both arms still wait for completion. Values below are
pooled over six rounds, in microseconds, sequential then batched.

| Eight layers | Encode median | Completion median | Completion p95 | Paired completion delta p95 |
|---|---:|---:|---:|---:|
| Direct | 128.875 → 45.624 | 1829.521 → 1637.730 | 3512.656 → 3783.730 | +1265.283 |
| Copy | 133.834 → 51.146 | 4948.250 → 4654.062 | 15285.280 → 13660.239 | +3254.756 |

The lower encoding cost did not establish a reliable end-to-end benefit.
The paired tail exceeded the allowed latency change, and sequential Copy
completion p95 was 3.09 times its median. Keep the batch path experimental.

## Third run on December 16, 2026

The Apple M4 run at 18:59 JST returned INCONCLUSIVE. Eight paired tail
checks exceeded their limits. Two-layer Copy also failed the noise checks
for completion and commit wait. Keep the sequential path as the default.

Times are in microseconds. Pairs show sequential then batched measurements.
The last column takes the p95 of the differences within each pair. This
can be positive even when the two pooled p95 values suggest a speedup.

| Path | Layers | Encode median | Completion median | Completion p95 | Paired completion delta p95 |
|---|---:|---:|---:|---:|---:|
| Direct | 1 | 25.396 → 25.750 | 537.958 → 540.605 | 676.596 → 673.844 | +81.051 |
| Direct | 2 | 55.980 → 39.729 | 1002.875 → 965.208 | 1424.783 → 1562.287 | +352.418 |
| Direct | 4 | 85.729 → 44.855 | 1304.021 → 1212.521 | 1502.028 → 1376.804 | +47.614 |
| Direct | 8 | 131.812 → 47.062 | 1824.062 → 1624.333 | 2323.539 → 2227.619 | +76.337 |
| Copy | 1 | 38.625 → 38.751 | 1141.271 → 1122.958 | 2238.944 → 2058.989 | +644.162 |
| Copy | 2 | 58.854 → 42.979 | 1772.958 → 1728.438 | 5939.852 → 4443.763 | +1668.023 |
| Copy | 4 | 86.875 → 48.125 | 3103.166 → 2987.416 | 4685.285 → 4696.052 | +923.702 |
| Copy | 8 | 135.458 → 51.875 | 4934.605 → 4660.958 | 8239.625 → 7243.554 | +1093.375 |

Two-layer Direct is a useful regression case. Its median encode time fell
by about 16 µs, while the paired p95 increase in commit wait alone was
301 µs. The sample cannot isolate the contribution of host contention.
Retain the separate encode and commit-wait measurements in future runs.

## Fourth run on December 16, 2026

At 19:22 JST all Direct configurations stayed within the paired limits.
Copy exceeded six limits across one, four and eight layers. For eight
layers, batched commit-to-completion p95 was 3.19 times its median.
The verdict remains INCONCLUSIVE. The one-minute host load average fell
from 21.8 to 20.4 during timing.

Times are in microseconds, sequential then batched. The paired column
measures the p95 of the per-pair change in full-frame time.

| Path | Layers | Encode median | Completion median | Completion p95 | Paired completion delta p95 |
|---|---:|---:|---:|---:|---:|
| Direct | 1 | 17.584 → 18.166 | 420.479 → 421.667 | 483.877 → 488.013 | +54.512 |
| Direct | 2 | 41.541 → 29.063 | 685.333 → 629.000 | 808.029 → 781.560 | +52.724 |
| Direct | 4 | 71.645 → 35.875 | 987.062 → 929.500 | 1495.619 → 1338.898 | +87.854 |
| Direct | 8 | 123.230 → 42.938 | 1631.958 → 1461.708 | 2069.062 → 1790.466 | +7.228 |
| Copy | 1 | 23.584 → 23.625 | 699.521 → 707.562 | 972.696 → 997.313 | +151.359 |
| Copy | 2 | 52.541 → 36.709 | 1356.479 → 1300.312 | 1944.823 → 1976.746 | +230.919 |
| Copy | 4 | 78.770 → 41.666 | 2380.938 → 2282.396 | 3147.352 → 3150.795 | +583.156 |
| Copy | 8 | 128.833 → 48.375 | 4801.375 → 4688.000 | 8177.629 → 8674.071 | +2048.173 |

Eight-layer Direct reduced median encode time by 65% and median
full-frame time by 10%. Eight-layer Copy reduced median encode time
by 62% but saved only 2% on the full frame. Measure upload and GPU
queue time separately in the next Copy investigation. Keep the same
end-to-end acceptance limits and the sequential default.

## Fifth run on December 16, 2026

The result was inconclusive. One-minute host load averaged 16.23 before
the speed test and 14.23 afterward. The spread of encode times exceeded
the noise limit for eight Direct layers and all four Copy configurations.
Times are microseconds. The final column is the 95th percentile of the
within-pair difference in full-frame time.

| Path | Layers | Encode median | Completion median | Completion p95 | Paired completion delta p95 |
|---|---:|---:|---:|---:|---:|
| Direct | 1 | 7.458 → 7.604 | 364.854 → 363.916 | 533.646 → 526.394 | +77.963 |
| Direct | 2 | 14.375 → 7.750 | 514.562 → 469.542 | 601.582 → 542.756 | +1.808 |
| Direct | 4 | 29.730 → 9.084 | 692.146 → 600.084 | 842.427 → 717.841 | +7.764 |
| Direct | 8 | 68.062 → 13.980 | 1313.521 → 1050.438 | 1816.869 → 1505.340 | -2.629 |
| Copy | 1 | 17.438 → 18.083 | 673.020 → 682.542 | 937.211 → 922.116 | +174.403 |
| Copy | 2 | 25.000 → 14.688 | 984.354 → 961.313 | 1923.340 → 1688.868 | +354.881 |
| Copy | 4 | 54.562 → 24.708 | 2113.834 → 1961.834 | 2955.317 → 2767.827 | +586.771 |
| Copy | 8 | 93.230 → 28.021 | 3894.021 → 3690.937 | 5309.413 → 5621.258 | +953.898 |

Eight Direct layers saved 263 µs at the full-frame median. For eight
Copy layers, the median fell by 203 µs while the p95 rose by 312 µs.
Keep sequential rendering as the default. Device memory stayed flat
across rounds. After teardown, Direct with one layer showed a 720 KiB
increase and all other cases returned to baseline.

## Sixth run on December 16, 2026

[The pointer-based implementation](https://github.com/tacogips/gekko/commit/6e6a747)
writes the batch plan into caller-owned storage. Both paths ran in
alternating order in the same process. Units are microseconds, with
sequential rendering first. Compare the two arms within this run because
host load and baseline times changed between runs.

| Path | Layers | Encode median | Completion median | Completion p95 | Paired completion delta p95 |
|---|---:|---:|---:|---:|---:|
| Direct | 1 | 12.854 → 12.708 | 375.562 → 373.312 | 588.431 → 590.490 | +80.866 |
| Direct | 2 | 22.667 → 13.208 | 531.438 → 483.604 | 615.546 → 575.844 | +6.196 |
| Direct | 4 | 50.916 → 23.188 | 811.938 → 742.812 | 1026.763 → 987.058 | +74.523 |
| Direct | 8 | 105.770 → 36.229 | 1671.834 → 1481.146 | 2511.330 → 2041.596 | +195.158 |
| Copy | 1 | 15.375 → 15.854 | 719.938 → 708.688 | 1041.693 → 1108.133 | +200.914 |
| Copy | 2 | 30.562 → 20.458 | 1058.792 → 1028.146 | 1355.161 → 1312.798 | +134.362 |
| Copy | 4 | 59.417 → 30.188 | 1975.208 → 1864.104 | 2671.077 → 2546.765 | +239.844 |
| Copy | 8 | 106.521 → 40.312 | 4383.542 → 4132.375 | 5413.250 → 4933.654 | +760.077 |

Both eight-layer configurations improved at the median and p95. Single-layer
Copy exceeded two paired p95 limits. Commit and wait increased by 130 µs
against a 98 µs limit and the full frame increased by 201 µs against a
156 µs limit. Four-layer Direct and two-layer Copy exceeded the encode
noise limit. The overall verdict remains inconclusive.

The 360 single-layer Copy pairs used a one-minute host load average of
15.72 at the start of timing and 13.15 at the end. With linear interpolation
at 0.95 × (n − 1), the p95 of batch minus sequential was 130.1 µs for
commit and wait and 200.9 µs for full-frame time. Reversing the subtraction
gave 136.9 µs and 201.6 µs. Both arms saw slow frames. The timing
samples alone cannot identify the scheduling cause. Device memory stayed
flat across rounds. The post-destroy delta was 720 KiB on Direct with one
layer and zero for the other seven configurations.

## Seventh run and three sequential controls

After draining warmup and parity autorelease pools, all eight 1920 × 1080
comparisons matched byte for byte. Tracking reported zero outstanding
allocations and zero bad frees in each case. The verdict was **inconclusive**.
Full-frame times in milliseconds include submission and completion wait.

| Path | Layers | Median sequential → batch | p95 sequential → batch | p95 of paired differences |
|---|---:|---:|---:|---:|
| Direct | 8 | 1.228 → 0.974 | 2.067 → 1.694 | +0.025 |
| Copy | 8 | 3.288 → 3.030 | 4.411 → 4.202 | +0.788 |
| Copy | 1 | 0.626 → 0.635 | 0.906 → 0.909 | +0.269 |

Three follow-up runs of `diagnose_pairing.py` used the sequential path in
both timed arms. For eight-layer Copy, the p95 of paired full-frame differences
divided by the reference p95 reached 12.1%, 16.5% and 27.1%. Two controls
exceeded the 15% limit despite identical dispatch. For single-layer Copy,
the controls reached 9.6%, 9.3% and 13.6%, all below the 29.7% measured
in the sequential versus batch run. The controls were separate runs and
cannot explain away the single-layer result. Keep the sequential default
and repeat under isolated load before drawing a performance conclusion.
