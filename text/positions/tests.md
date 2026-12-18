# Independent positions tests

`text/positions/regression` is an external consumer of the public collector. Its six fixed examples specify the expected result and scalar lookup calls directly: ordered and reversed matching edges are accepted; missing, duplicate, conflicting, and out-of-range events use the scalar result. The fallback must receive parent index 12 for local offset 2 in a line beginning at 10, and its distinct secondary value must survive. The driver also checks the returned local and byte offsets. It does not inspect the collector's staging representation. These synthetic checks supplement, rather than replace, the existing same-line CoreText consumer, memory checks, replay controls, benchmarks, and the three required mutations.

`check.py` builds and runs this driver in both optimization modes and requires its exact success marker. Its isolated mutation controls also build and run a clean baseline, replace the bit-equality acceptance condition so conflicting edges are incorrectly accepted, require exit 1 with `REGRESSION_FAIL conflict`, restore the original source, and rebuild and rerun successfully. Compilation failures are not accepted as mutant detection. The original wrong-index, lost-secondary, and premature-publication controls remain in place.

Verification in this worker:

- `mise exec -- odin check text/positions/regression -vet`: exit 0; complete log `../../../../../../../private/tmp/caret-positions-regression-check.log`. The compiler check emits no binary. Mise reported a denied cache write, but the command completed successfully.
- Python parsed `text/positions/check.py` successfully (exit 0).
- Runtime regression, mutation controls, benchmarks, and `.riela/workflows/caret-positions/verify.py` were not run in this worker. The checkout's `.raven` is a symlink outside its writable roots, so required verification binaries and logs cannot be created there. No passing runtime or mutation result is claimed. The coordinator must run the full verification with writable `.raven` and retain its complete log and exit status.
