# Scoped render pass measurements

Apple M4, 1920 × 1080, Odin dev-2026-12-nightly 709b1cf, 2026-12-18.
Two runs under concurrent development load. Each cell gives separate passes
followed by one shared pass, in milliseconds from command acquisition through
retirement and cleanup. Copy includes the source upload. Times include CPU
work and waiting for Metal. They cannot isolate the cost of a memory copy.

| Source and layers | Median run 1 | Median run 2 | p99 run 1 | p99 run 2 |
|---|---|---|---|---|
| Direct 1 | 1.091 / 0.805 | 1.065 / 0.779 | 3.425 / 8.320 | 1.422 / 2.145 |
| Direct 4 | 1.281 / 0.886 | 1.265 / 0.871 | 15.422 / 9.908 | 1.830 / 1.478 |
| Direct 16 | 2.670 / 0.990 | 2.746 / 1.024 | 42.078 / 32.513 | 10.012 / 9.630 |
| Copy 1 | 2.129 / 1.684 | 1.749 / 1.441 | 53.770 / 13.884 | 44.062 / 11.011 |
| Copy 4 | 2.223 / 1.744 | 2.075 / 1.659 | 39.709 / 8.930 | 48.165 / 13.333 |
| Copy 16 | 3.274 / 1.602 | 3.593 / 1.806 | 27.890 / 41.491 | 25.724 / 6.335 |

Only Direct 4, Direct 16 and Copy 4 met the replication filter in both runs.
Direct 1 regressed at p99 twice. Copy 16 regressed at p95 and p99 in run 1.
Copy 1 regressed at p95 in run 2 (3.179 to 3.586 ms). Repeat under controlled
load before deciding on adoption. The default stays unchanged.

Run `mise exec -- sh pixel_buffer/pass/benchmark/run.sh` at the checkout root.
Each run records 10 warm-up pairs and measures 100 pairs per scene, alternating
submission order. Both runs had 100 valid GPU pairs per scene. Accounting
uses a separate build. The stage reconstructs report.json from the raw logs
and requires an exact match. The first printed path contains those artifacts.
