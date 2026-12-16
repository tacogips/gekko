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
