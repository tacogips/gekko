# Projected Pass — Implementation & Verification Review (Round 2)

## Verdict

**APPROVED** (`approved: true`).

All five blocking findings and the non-blocking cleanup notes from Round 1 have been resolved under `projected/`. Auditing the full diff, source files, tests, external consumer, replay harness, control script, control logs, and the fresh verification log (`.raven/projected-pass-verify.log`) against `.riela/workflows/projected-pass/README.md`, `projected/design.md`, `projected/proofs/Projected.lean`, and `projected/lifetime.qnt` finds no remaining blocking defects, omitted required cases, or false-positive controls.

---

## Independent Verification Basis

1. **Scope & pinned contract isolation:**
   - Verified zero changes outside `projected/` since the workflow baseline (`git diff --stat 59d91b6 -- . ':!projected'` is empty).
   - Verified SHA-256 hashes of `projected/design.md`, `projected/proofs/Projected.lean`, and `projected/lifetime.qnt` match `.raven/projected-pass-contract.json` byte-for-byte.
   - Verified `#+test` tags on both `projected/projected_test.odin` and `projected/projected_independent_test.odin`.

2. **Package boundaries & Darwin isolation (re-executed in foreground, all exit 0):**
   - `mise exec -- python -B .agents/skills/odin-package-design/scripts/darwin_imports.py . --portable projected/lifetime` (`Darwin imports checked in 157 production files`).
   - `mise exec -- python -B .agents/skills/odin-package-design/scripts/deps.py projected/lifetime --forbid gpu --forbid metal --forbid gputest` (`projected/lifetime`).
   - `mise exec -- python -B .agents/skills/odin-package-design/scripts/deps.py projected --forbid gputest --forbid scene_paint --forbid window --forbid ui --forbid bridge` (`gpu`, `metal`, `projected`, `projected/lifetime`).
   - `mise exec -- python -B .agents/skills/odin-package-design/scripts/deps.py projected/replay --forbid gpu --forbid metal --forbid gputest` (`projected/lifetime`, `projected/replay`, `vendor/raven/quint-odin`).
   - `mise exec -- python -B .agents/skills/odin-package-design/scripts/deps.py projected/consumer --require projected --require gpu --forbid-tests-under projected`.

3. **Fresh verification log (`.raven/projected-pass-verify.log`, generated after all source edits, all exit 0, zero Metal validation diagnostics):**
   - `.raven/raven lean prove projected/proofs/Projected.lean`: `axiom audit ok: projected/proofs/Projected.lean (60 declarations, 46 theorems, only propext/Classical.choice/Quot.sound)` (exit 0).
   - `.raven/raven quint check projected/lifetime.qnt` (exit 0).
   - `deps.py projected/consumer --require projected --require gpu --forbid-tests-under projected` (exit 0).
   - `odin test projected -vet -o:none` under `MTL_DEBUG_LAYER=1` with `ODIN_TEST_RANDOM_SEED=12345` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`: `Metal API Validation Enabled`, `Finished 69 tests in 453.898ms. All tests were successful.` (exit 0).
   - `odin run projected/consumer -vet -o:none` under `MTL_DEBUG_LAYER=1`: `Metal API Validation Enabled`, `PROJECTED_CONSUMER_OK` (exit 0).
   - `odin test projected -vet -o:speed` under `MTL_DEBUG_LAYER=1` with `ODIN_TEST_RANDOM_SEED=12345` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`: `Metal API Validation Enabled`, `Finished 69 tests in 292.31ms. All tests were successful.` (exit 0).
   - `odin run projected/consumer -vet -o:speed` under `MTL_DEBUG_LAYER=1`: `Metal API Validation Enabled`, `PROJECTED_CONSUMER_OK` (exit 0).
   - `.raven/raven quint test projected/lifetime.qnt safe 100 60 12345` (`RAVEN_RUNNER=projected/replay`): `[ok] No violation found`, `Replayed 100 traces` (exit 0).
   - `python -B projected/controls.py <fresh-dir>/controls`: `PROJECTED_CONTROLS_OK` (exit 0).

4. **Direct audit of individual control logs from the fresh run:**
   - `lean-original.log` / `lean-mutant.log` / `lean-restored.log`: `#eval Projected.vectors` produces `[0, 384, ..., 1]`, mutating `bytes 1 2 3` -> `bytes 1 1 3` produces `[0, 256, ..., 1]` caught as `LEAN_VECTOR_MISMATCH index=1 expected=384 actual=256`, restored matches original.
   - `prod-test-original.log` / `prod-test-mutant.log` / `prod-test-restored.log`: 69 tests pass on original, mutating `checked_bytes(1, 2, 3), i64(384)` -> `385` fails exit 1 naming `projected_test.odin:15:test_vectors_match_lean()` (`expected checked_bytes(1, 2, 3) to be 385, got 384`), restored passes 69/69.
   - `quint-directed.log` / `quint-directed-mutant.log` / `quint-directed-restored.log`: all four witnesses (`reverseTest`, `cancelPendingTest`, `discardTest`, `exhaustionTest`) pass 4/4, mutating `slots.nth(0).ph == 2` -> `3` fails exit 1 naming `cancelPendingTest` (`3 passing`, `1 failed`), restored passes 4/4.
   - `replay-original.log` / `replay-corrupt.log` / `replay-restored.log`: `Replayed 1 traces` (exit 0), corrupting `slots[0].ph` at step 60 fails exit 1 with `step 60 action poll kind STATE_MISMATCH` and `field slots[0].ph: expected 1 actual 0`, restored passes (`Replayed 1 traces`, exit 0).
   - `consumer-original.log` / `consumer-mutant.log` / `consumer-restored.log`: `PROJECTED_CONSUMER_OK` under `Metal API Validation Enabled` (exit 0), mutating `bgra=30,` -> `31,` fails exit 1 with `PIXEL_MISMATCH field=bgra[0] expected=31 actual=30` and no `PROJECTED_CONSUMER_OK`, restored passes (`PROJECTED_CONSUMER_OK`, exit 0).

---

## Resolution of Round 1 Blocking Findings

1. **Stage 6 `isShareable()` exclusion — Resolved (`projected/encode.odin:176-178`, `projected/projected_test.odin:337-350`, `projected/projected_independent_test.odin:2412-2464`).**
   - Stage 6 now checks `rawptr(tex->iosurface()) != nil || bool(tex->isShareable())` and returns `Error.Unsupported`.
   - Real-Metal tests construct a `.Private` shareable texture via `newSharedTextureWithDescriptor`, verify `isShareable() == true` and `iosurface() == nil`, and confirm `Error.Unsupported` (preceding bad geometry and `Empty`, preserving counters and the `Reserved` slot).

2. **Complete, non-false-positive controls in `projected/controls.py` — Resolved (`projected/controls.py:86-252`, `projected/projected_test.odin:13-84`).**
   - `control_lean()` evaluates `#eval Projected.vectors` on a scratch Lean copy, compares all 16 entries to independent constants, runs the production Odin test suite (`test_vectors_match_lean`, now covering all 16 vectors including indices `9..15` via `lt.apply`) on a scratch copy of the package tree, and executes real on-disk mutation -> exact named discrepancy -> restore -> re-run pass cycles on both the Lean scratch file and the production Odin test copy.
   - `control_directed()` runs `quint test` on a scratch copy of `projected/lifetime.qnt`, verifies all four named witnesses (`reverseTest`, `cancelPendingTest`, `discardTest`, `exhaustionTest`), mutates `cancelPendingTest`'s phase expectation, confirms nonzero exit naming `cancelPendingTest`, restores, and re-runs to 4/4 pass.

3. **Data race on global `next_pass_id` — Resolved (`projected/projected.odin:191-205`, `projected/projected_independent_test.odin:1304-1326`).**
   - Factored `issue_pass_id_from(counter: ^u64)` (used by `issue_pass_id` under `next_pass_mu`).
   - `test_ind_pass_id_monotonic_exhaustion` tests monotonicity and `max(u64)` exhaustion on a test-local counter and asserts `gb > ga` on the locked global issuer without mutating `next_pass_id`.

4. **Mandatory Metal pixel and lifecycle cases in `projected/consumer/main.odin` — Resolved (`projected/consumer/main.odin:402-445, 465-544, 608-634`).**
   - `scene_depth_rules` verifies farther-later plane depth replacement (`red(z=0.2)` then `blue(z=0.8)` with a `z=0.5` connector), `alpha == 0` transparent margin and `opacity == 0` no-depth-write preservation, and partial-alpha (`128/255`) depth write occluding a farther connector while passing a nearer one.
   - `scene_clip_and_near` verifies negative-`z` clipping to exact background on both a near-crossing plane and a near-crossing connector, partially-offscreen negative and over-extent scissor clamping, and a mixed batch with completely-offscreen skipped plane and link proving intact slot-local `i` and `pn + j` instance indexing.
   - `scene_discard_encoded` exercises encoding a batch (`Encoded`, `destroy == .Busy`), precommit `gt.discard(&k)`, `proj.cancel(&c.pass, tok) == .None`, duplicate cancel `Busy`, and clean slot reuse at `gen + 1`.

5. **Failure-path, partial-encoding, and pure pre-narrowing tests — Resolved (`projected/encode.odin:73-83, 251-255, 341-345, 364-368`, `projected/projected.odin:165-173, 890-893`, `projected/projected_test.odin:87-115, 387-528`, `projected/projected_independent_test.odin:2040-2403`).**
   - Added pure `target_dims_ok` / `source_dims_ok` pre-narrowing unsigned dimension gates tested across `0`, bounds, `max(int) + 1`, and `max(u64)`.
   - Added thread-local test seams and Metal unit tests for descriptor-stage failure (`fault_overlay_pass` -> `Unavailable`, zero writes/counters, `Reserved`), mid-batch fault after issued draws (`fault_after_draws` -> `Discard_Required`, full mapped batch bytes, exact issued draw count, retained pins, `Pending` on committed cancel vs `None` on unsubmitted cancel), and `complete()` observing command `.Error` (`fault_complete_error` -> `GPU_Error`, `terminal_failures +1`, `submitted_current -1`, single-slot unpin while sibling slot stays `Submitted`, duplicate poll `Busy`).

---

## Resolution of Round 1 Non-Blocking Notes & Residual Observations

- Resolved: explicit `enc->setDepthClipMode(.Clip)` (`projected/encode.odin:318`), decoupled `prior_pins := s.ind_pins` (`projected/replay/main.odin:179`), `if hi <= lo { return 0 }` in `checked_axis` (`projected/projected.odin:314-316`), single shader-library compilation in `init` (`projected/projected.odin:615-631`), and additional Stage 6 source-class Metal tests (`RGBA8Unorm` admission, `R8Unorm`, mipmapped, and `.Untracked` rejection).
- Residual non-blocking notes:
  1. Heap-backed and framebuffer-only source rejection remain verified by inspection of `common_class_ok` (`tex->heap() != nil`) and Stage 6 (`bool(tex->isFramebufferOnly())`) rather than on-device Metal fixture creation (already documented in `projected/implementation.md` and `projected/tests.md`).
  2. No performance speedup is claimed; paired performance measurements remain separate from this functional approval.
