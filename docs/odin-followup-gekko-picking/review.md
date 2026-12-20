# Picking implementation review

Approved. No blocking findings. The new self-crossing fixture closes the final finding from attempt 16. At the interior intersection of nonadjacent segments, it asserts segment 0, parameter 0.5, the intersection point, zero squared distance, and a hit at zero radius.

The API reuses `paths.Point` in logical screen coordinates, returns the original segment index, and borrows the input for the call. The scan validates vertices through the end of the slice and replaces the winner only on strict improvement. The stroke test compares against the exact squared radius even when the reported squared distance rounds to zero. The focused tests cover both connector legs at three zoom levels and two pans, invalid and degenerate inputs, extreme finite values, and zero allocation or resize attempts through both context allocators.

Lean establishes the projection numerator clamp and the minimum squared offset, plus the earlier-index tie rule for an ordered update. The native suite compares both compiled Odin APIs against an independent rational interpolation oracle over 390,625 vertex triples and queries. The earlier tie, clamp, and early-return mutation logs each record terminal exit 1. The package closure contains `paths`, `tests/picking`, and the existing `metal` dependency of the paths renderer. The picking code adds no imports. The reviewed diff contains no renderer, document, selection, or workflow changes.

## Verification evidence

| Check | Terminal exit | Complete log |
| --- | --- | --- |
| `mise run --jobs 1 verify:picking`, routed by `comm-000062` | 0 | `verification/attempt.ld7i03tz/verify.log` |
| Independent consumer run, debug, 20 tests | 0 | `.raven/picking-review-attempt17.MWFa9YFM/consumer-debug.log` |
| Independent consumer run, speed, 20 tests | 0 | `.raven/picking-review-attempt17.MWFa9YFM/consumer-speed.log` |
| Compiler dependency closure | 0 | `.raven/picking-review-attempt17.MWFa9YFM/dependencies.log` |

The routed log matches the runner's read-only copy and SHA-256 `eb695459ded71bc06a5745fadb2ee8b3806448e36967dd811d2696206a19771b`. Raven Lean and the axiom audit passed. All 21 tests passed in debug in 12m54.537278s and in speed mode in 2m3.61862s. Mise reported two cache-write warnings and completed successfully. The interruptions in the implementation and test notes refer to earlier runs. The current log and routed terminal status are preserved in `.raven/picking-review-attempt17.MWFa9YFM/routed.log` and `.raven/picking-review-attempt17.MWFa9YFM/routed-status.txt`.
