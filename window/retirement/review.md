# Retained Window Retirement Final Review

## Verdict

**APPROVED** (`approved: true`).

All four blocking defects and both non-blocking items from the prior review (`verify-attempt-2`) have been resolved and verified against the fresh verification log (`$(.raven/raven home)/window-retirement-verify.log`, evidence directory `window-retirement.kvj5z2v3`, completed `2026-12-18 11:44:49` after all source/test mtimes <= `11:40:44`). The full diff since baseline `8fb9f78` satisfies `.riela/workflows/window-retirement/README.md`, `window/retirement/design.md`, `window/retirement/proofs/Retirement.lean`, and `window/retirement/lifetime.qnt`.

## Evidence Inspected

- **Baseline & diff scope (`8fb9f78..HEAD`)**:
  - Production changes strictly inside `window/`: `window/retirement/retirement.odin`, `window/retained.odin`, `window/backend.odin`, `window/session.odin`, `window/types.odin`.
  - Existing `window` tests, `window/lifecycle.qnt`, `window/Coordinates.lean`, `window/appkit.odin`, `window/classes.odin`, `window/fake.odin`, `window/frame.odin`, `window/resident.odin`, and `window/resident_driver.odin` are untouched.
  - Audited contract hashes in `.raven/window-retirement-contract.json` match current `window/retirement/design.md` (`b53c9c31...`), `window/retirement/proofs/Retirement.lean` (`c00f1958...`), and `window/retirement/lifetime.qnt` (`34f4ebdf...`) byte-for-byte.
- **Fresh verification log**: `$(.raven/raven home)/window-retirement-verify.log` (`exit 0` on every step; checkout inputs verified byte-identical after completion):
  - Lean proof audit: `axiom audit ok: window/retirement/proofs/Retirement.lean (161 declarations, 63 theorems, only propext/Classical.choice/Quot.sound)` (`exit 0`).
  - Quint typecheck: `lifetime.qnt` (`exit 0`).
  - Compiler dependency closure (`deps.py`): `window/retirement` (only `window/retirement`, zero imports), `window/retirement/replay` (`vendor/raven/quint-odin`, `window/retirement`, `window/retirement/replay`), `window/retirement/consumer` (`gpu`, `metal`, `window`, `window/retirement`, `window/retirement/consumer`, zero test imports under `window`).
  - Both `-vet -o:none` and `-vet -o:speed` with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`:
    - `odin test window/retirement` (seed `12345`): `17/17` tests passed (`5` in `retirement_test.odin`, `10` in `retirement_independent_test.odin`, `2` in `retirement_independent2_test.odin`).
    - `odin test window` (`ODIN_TEST_INLINE=true`): `153/153` tests passed (`17` in `retained_test.odin`, `24` in `retained_independent_test.odin`, `5` in `retained_independent2_test.odin`, plus all `107` existing `window` tests).
    - `odin run window/retirement/consumer` (`MTL_DEBUG_LAYER=1`): `Metal API Validation Enabled`, `RETIREMENT_CONSUMER_OK`, zero Metal validation diagnostics (`exit 0`).
  - Quint 100-trace replay (`lifetime.qnt`, invariant `safe`, length `60`, seed `12345`, runner `window/retirement/replay`): `[ok] No violation found`, `Replayed 100 traces` (`exit 0`).
- **Controls sub-logs** (`$(.raven/raven home)/window-retirement.kvj5z2v3/controls/logs/01`..`22` and `traces/`):
  - `01`-`03`: `1200` Lean/Odin vector rows identical (`exit 0`).
  - `04`-`06`: `deps.py` closures for `window/retirement`, `window/retirement/replay`, `window/retirement/consumer` (`exit 0`).
  - `07`-`13`: Isolated clean builds and runs (`clean-window` 153/153, `clean-retirement` 17/17, `replay --directed`, `replay --negative`, `consumer` with Metal validation, all `exit 0`).
  - `14`-`17`: Quint directed witnesses generated via `quint test --backend rust --match ^<name>$ --max-samples 1 --seed 12345 --out-itf {test}.itf.json` (`lateTest.itf.json`: 14 states; `hostTest.itf.json`: 10 states) and replayed cleanly (`Replayed 1 traces`, `exit 0`).
  - `18`: Corrupted `lateTest` row `6` (`action sample`, `timed` mutated `1 -> 2`) rejected with `exit 1` at `step 6`, `field timed`.
  - `19`: `mut-premature` (GPU-debt bypass `if obs.remaining == 0` -> `if true` in `window/retained.odin`) caught by `retained_budget_zero_pending_until_late_completion` (`expected rep.status to be Pending, got Done`, `exit 1`).
  - `20`: `mut-late` (missing `finished` release increment in `window/frame.odin`) caught by `retained_never_completing_across_turns_then_discharge` (`expected done.status to be Done, got Pending`, `exit 1`).
  - `21`: `mut-host` (host-deferral consent bypass in `window/retained.odin`) caught by `retained_host_deferral_at_zero_debt` (`expected rep.status to be Pending, got Done`, `exit 1`).
  - `22`: `restored-window` passes all `153/153` tests with identical assertions (`exit 0`); `RETIREMENT_CONTROLS_OK`.

## Resolution of Prior Review Findings

1. **GPU error polling order and failure precedence (`window/retained.odin:321-358, 397-405, 479-499`) — Resolved.**
   `ret_observe` now executes `snap := gpu_stats_snapshot(&w.gpu)` (`.Acquire` on `finished`) *before* `ret_latch_gpu(o, snap.failed)`, and `ret_feed` calls `ret_latch_gpu(o)` and `ret_snapshot_result(o)` before `ret_final_cleanup(o)` sets `w.phase = .Closed`. `ret_snapshot_result` also latches any `.Gpu` failure synthesized by `window_result` onto `o.w` before rebuilding the result, preventing transient failures. Verified by `retained_independent_gpu_error_on_discharging_sample_keeps_diag` (discharging error, exact-budget discharge, and same-sample expiring positive-debt precedence) and `retained_independent2_long_gpu_diagnostic_truncated_at_capacity`.
2. **Quint directed witness traces & corruption control (`window/retirement/controls.py:234-299`) — Resolved.**
   Replaced the broken `quint run --run` invocation and silent random-trace fallback with `quint test --backend rust --match ^<name>$ --max-samples 1 --seed 12345 --out-itf {test}.itf.json` requiring `exit 0`, replaying both genuine directed traces (`lateTest` 14 states, `hostTest` 10 states) and corrupting post-close row `6` (`timed`) of `lateTest`.
3. **Previously omitted driver test cases (`window/retained_independent_test.odin:846-1537`, `window/retained_independent2_test.odin`) — Resolved.**
   Now covered and executed in both `-o:none` and `-o:speed`:
   - Real concurrent worker thread last-access publication (`retained_independent_concurrent_worker_last_access`, `retained_independent_concurrent_worker_gpu_error_discharge`).
   - Driver counters at `max(u32)` (`retained_independent_max_u32_pre_draw_saturation`, `retained_independent_max_u32_post_draw_counter_refusal`).
   - Remaining `window_frame_cycle` disposition paths (`retained_independent_frame_disposition_attach_and_predraw_paths`).
   - Post-init-entry failure paths (`fail_front`, `front_script`, `fail_sample`, `fail_prepare`, `Loop_Exited`) running the full retained protocol (`retained_independent_post_init_failures_full_protocol`).
   - Combined cross-domain hook/Fake-ledger ordering (`retained_independent_combined_hook_ledger_order`), `window_native_closed`, and repeated close (`retained_independent_native_closed_and_repeated_close`).
   - Additional edge cases in `retained_independent2_test.odin` (`completed` leading `finished`, completion inside `reconcile`, 300-byte diagnostic truncation to 256, `(nil, .None)` owner allocation failure, injected-clock non-expiry on progress turns) and `retirement_independent2_test.odin` (`delay` i128 oracle grid and 5000-slot exhaustion).
4. **Host-debt bypass mutation & portable closure checks (`window/retirement/controls.py:172-205, 335-343`) — Resolved.**
   Added dedicated `mut-host` mutation verified against `retained_host_deferral_at_zero_debt` and automated `deps.py` closure checks for `window/retirement`, `window/retirement/replay`, and `window/retirement/consumer`.
5. **Prior non-blocking notes (`window/retirement/replay/main.odin:141-158`, `window/retirement/consumer/main.odin:162-179`) — Resolved.**
   `replay/main.odin` now assigns `s.fx = i64(retdec.vector_effect(fx))` unconditionally in `act_sample`/`act_returned`, and `consumer/main.odin` resets all five readiness/ownership flags before the second native `run_retained` run.

## Non-Blocking Note

- `window/retained.odin:341-357`: In `ret_observe`, `ret_latch_gpu(o, snap.failed)` runs before the `obs.impossible` validation checks. If a corrupted/impossible snapshot carries a bogus `snap.failed > 0` with no prior failure (e.g., `submitted == 0, failed == 1`), `ret_latch_gpu` latches `Failure.Gpu` before `ret_quarantine_report` can latch `Failure.Submission`. Safety is unaffected (the owner is still quarantined, stays `Pending`, and never reconciles, releases, or destroys). Moving `ret_latch_gpu(o, snap.failed)` after the `obs.impossible` check (guarding `if !obs.impossible`) would ensure impossible-`failed` snapshots also latch `Failure.Submission` while preserving any earlier `.Gpu` failure and keeping the acquire-before-poll order intact.
