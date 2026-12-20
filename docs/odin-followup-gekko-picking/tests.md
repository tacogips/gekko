# Picking verification

- `mise run --jobs 1 verify:picking`: `.raven/picking-test-verification.log`. Raven's axiom audit passed; the runner reports all 15 tests passed in debug (12m13s) and speed (2m47s). The shell wrapper exited 1 after zsh rejected assignment to its read-only `status` variable, so the underlying mise exit status was not captured; this is not complete passing exit-status evidence.
- `mise exec -- python .agents/skills/odin-package-design/scripts/deps.py tests/picking --forbid vendor/raven`: exit 0; `.raven/picking-deps-test.log`. The compiler closure includes `paths`, `metal`, and `tests/picking`; the existing paths painter and encoder import metal.

Remaining coverage gaps identified by implementation: further extreme-coordinate fixtures, varied pan, and mutation sensitivity checks.

## Additional verification

Added `finite_large_distance_and_signed_zero` to exercise endpoint signed-zero copying and a large finite squared distance with hit and miss thresholds. Focused `mise exec -- odin test tests/picking -vet -debug -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=picking_test.finite_large_distance_and_signed_zero -out:.raven/picking-extra-debug` exited 0; log `.raven/picking-extra-debug.log`. The corresponding `-o:speed` run exited 0; log `.raven/picking-extra-speed.log`.

`mise run --jobs 1 verify:picking` after the edit was interrupted during the debug oracle, terminal exit 130; `.raven/picking-verification-after-extra.log` is incomplete and does not establish a pass. The proof and axiom audit passed before interruption. The remaining approved subnormal halfway and extreme unequal-denominator fixtures and the three mutation experiments have not been completed.

## Fresh full verification

- `mise run --jobs 1 verify:picking`: exit 0; complete log `.raven/picking-verifier.XXXXXXXX.log`. Raven Lean proof and axiom audit passed; all 20 tests passed in debug and speed modes. Debug took 30m47s and speed took 6m20s.
- `ps -Ao pid,etime,pcpu,comm` was denied by the sandbox during the long run; the verifier was retained and polled to its successful terminal exit.

## Independent rerun

- `mise run --jobs 1 verify:picking`: interrupted, exit 130; `.raven/picking-independent-verifier.log`. The Raven proof and axiom audit passed; debug completed 19 tests with one left undone, and speed did not run. This is not a full pass. The earlier complete 20-test debug and speed pass is recorded above.

## Independent verification attempt

- `mise run --jobs 1 verify:picking`: interrupted, terminal exit 130; log `.raven/picking-independent/verify.log`, status `.raven/picking-independent/exit-status`. The proof and axiom audit passed; the debug oracle did not finish and speed did not run. This is not a passing verifier result.
- `mise exec -- python .agents/skills/odin-package-design/scripts/deps.py tests/picking`: exit 0; `.raven/picking-independent/dependencies.log`. The closure contains `metal`, `paths`, and `tests/picking`.
- `python3 -B .agents/skills/odin-package-design/scripts/darwin_imports.py . --portable paths`: exit 1; existing `paths/encode.odin` and `paths/painter.odin` import Foundation and Metal. The whole `paths` package is not portable.
