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

## Investigating slow frames

For each arm, `frame.tail_from_p95` contains ranks 95 through 100 in ascending
frame time with the corresponding measurement from the other arm of each
pair. Ties retain pair order. Compare the same pair IDs when investigating a
stall. Adding stage percentiles would combine different frames. GPU intervals
overlap host work and waits. A missing GPU interval stays absent.

Two further Apple M4 runs under concurrent load gave the following stage
means in ms for Copy 16. Each row uses the six slowest shared-pass frames
and their matched controls. Values show separate / shared. The first column
identifies the SHA-256 prefix of the timing stream.

| Stream | Frame | Acquisition | Encoding | Completion wait | GPU |
|---|---|---|---|---|---|
| d71eeb79 | 16.819 / 18.268 | 1.358 / 14.050 | 1.534 / 0.132 | 13.838 / 4.012 | 1.618 / 0.343 |
| ac0e2fa7 | 7.051 / 27.536 | 2.529 / 11.456 | 0.503 / 0.116 | 3.714 / 15.866 | 1.495 / 0.460 |

This selection favors the control arm and is only useful for locating stalls.
Both samples show long acquisition times. Acquisition includes buffer access
and upload before the pass choice. A causal explanation needs a controlled
repeat with separate measurements for buffer locking and upload. Retain all
pairs for adoption decisions.
