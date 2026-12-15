# Resident Window Lifecycle Review

## Verdict

**Approved (`approved: true`).**

Independent audit of the full diff (`window/` and `tests/resident_window/`), the Lean proof and evaluator, the Quint model and traces, the direct-ITF `quint-odin` replay runner, the finite macOS native consumer, `check.py`, and the coordinator's fresh Attempt 10 verification log ([resident-window-workflow.log](../../.raven/resident-window-workflow.log), evidence `.raven/resident-window.862m6dgt`) found **no blocking findings**. All five blocking defects from the Attempt 7 review (B1–B5) have been resolved and verified end-to-end.

---

## Verification Evidence Audit (Attempt 10)

- **Freshness & scope:** All 63 pinned sources in `source_inventory_before` match their SHA-256 digests on disk with zero post-run edits (0 mismatches). Edits are strictly confined to `window/` and `tests/resident_window/`; `status_item/`, `vendor/`, `mise.toml`, git metadata, and workflows are untouched. Every test-only Odin file carries `#+test`.
- **Coordinator commands (all exit `0`):**
  1. `mise run build:raven`: exit `0`.
  2. `mise exec -- python -B tests/resident_window/check.py`: `RESULT PASS`, `FINAL EXIT STATUS 0` (127 foreground logged commands under `.raven/resident-window.862m6dgt/logs/`, scratch directory under `scripts/odin_paths.py` cleaned on exit).
  3. `mise run verify:packages`: exit `0` (all package closures clean, `tests/imports` passed).
  4. `mise run test:window`: exit `0` (106 Odin tests passed, `window/demo` built, `window/Coordinates.lean` proved, `window/lifecycle.qnt` checked, deferral and 100 random Quint traces replayed).
  5. `mise run test:status-item`: `RESULT PASS`, `FINAL EXIT STATUS 0`.

---

## Resolution of Prior Blocking Findings (B1–B5)

1. **B1 (Quit dropped when a stop occurs in the same `Live` turn) — Resolved:**
   - [window/resident_driver.odin](../../window/resident_driver.odin#L125-L138), [Contract.lean](../../tests/resident_window/Contract.lean#L100-L106), and [lifecycle.qnt](../../tests/resident_window/lifecycle.qnt#L58-L64) now accept `Turn_Quit` at `depth == 0` while `Stopping`, latching `quit` while preserving phase, stop reason, failure, and counters, and still ignoring `Wait`/`Open`/`Close`.
   - Proved in Lean (`quit_in_stopping_latches`, `stopping_ignores_nonquit_turns`, `path_quit_in_stopping`), replayed in `quitInStoppingLatchesTest`, verified by production mutation control `quit-in-stopping` (`row=12 op=turn_quit field=quit expected=1 actual=0`), and tested through `rd_run` in [window/resident_scenario_test.odin](../../window/resident_scenario_test.odin#L162-L235) across native close, hook close, and failure with and without outstanding GPU work.

2. **B2 (Consumer read `window.Frame` internals) — Resolved:**
   - [consumer/main.odin](../../tests/resident_window/consumer/main.odin#L196-L213) obtains metrics via `window.current_metrics(w)` and forwards `f` untouched to `paint.draw`.
   - [check.py](../../tests/resident_window/check.py#L315-L362) derives all `window.Frame` field names from `window/types.odin`, rejects any consumer field read, and verifies rejection via `control_frame_hygiene` (`f.metrics` rejected).

3. **B3 (Omitted native deallocation witnesses and consumer contract assertions) — Resolved:**
   - [consumer/driver.odin](../../tests/resident_window/consumer/driver.odin#L41-L110) registers five distinct ObjC sentinel classes (`ResidentConsumerSentinel0..4`) with a dedicated association key (`&g_witness_key`) for `NSWindow`, `MTKView`, `GekkoWindowDelegate`, `OdinMTKViewDelegate`, and `NSMenu` (via `NSMenuDidAddItemNotification`).
   - All 6 native scenarios (`reopen`, `menu_close`, `idle_quit`, `rejected`, `cycles`, `ordinary`) pass in both debug and speed with exact `deallocated == attached` counts (`reopen` 2/2/2/2/2, `menu_close` 1/1/1/1/2, `idle_quit` 0/0/0/0/1, `rejected` 2/2/2/2/1, `cycles` 3/3/3/3/1, `ordinary` 1/1/1/1/0) after bounded final pumps.
   - Visibility (`isVisible`), accessory policy (`activationPolicy == 1`), unchanged `NSApp` delegate, `!isRunning`, paired `on_init`/`on_close` per accepted generation (and `0`/`0` on `Init_Rejected`) with fresh painter bindings, `si.take_overflow`, exact `si.Event` `(handle, revision, id)`, benign process-local event dispatch while closed (`closed_event_sent`), positive `closed_pumps`, post-batch `si.update`, single `pump` per turn, `release_menu()` before `si.update`/`si.detach`, and restoring `context.allocator` before `tracking_allocator_destroy` are all implemented and passing.

4. **B4 (Omitted cases across random Quint, directed traces, unit/native tests, and replay architecture) — Resolved:**
   - Guided random exploration in [lifecycle.qnt](../../tests/resident_window/lifecycle.qnt#L245-L299) (retaining unguided `allMoves` and `stutter`) covers all 8 phases across 80 random traces (`42` boundary + `38` zero inits; phase counts: `0:196, 1:758, 2:262, 3:604, 4:368, 5:122, 6:176, 7:2394`), all 19 operations, 16 phase transitions, 44 submissions, 44 completions, 72 traces with reopen, and 1,496 non-stutter no-ops, enforced by `check_random_coverage`.
   - 27 directed Quint traces cover startup drain with outstanding work (`startupDrainFrontFailTest`, `startupDrainRequestedTest`, `startupOutcomesTest`, `startupDrainQuitMidDrainTest`), `quitInStoppingLatchesTest`, `endedAfterQuitIgnoresRepliesTest`, `endedReplyPayloadsTest` (args `0..3`), `maxSerialWaitCloseQuitTest`, `liveOpenKeepsSessionTest`, `drainingIgnoresTurnsTest`, `requestedThenNativeCloseTest`, `asyncGpuFailureLiveTest`, and `gpuFailureAfterCloseTest`. All 3,566 rows match pairwise across Lean (`177` theorems, standard axioms only), Quint (Rust backend), and production Odin (debug and speed).
   - [replay/replay_test.odin](../../tests/resident_window/replay/replay_test.odin) imports `vendor/raven/quint-odin` (`q.Model(Sut)`, `q.integer`, `q.replay`) directly over positional ITF `argv` paths via `@(init) replay_save_args` and passes all 13 malformed-ITF/CLI negative tests in both debug and speed.
   - [window/resident_scenario_test.odin](../../window/resident_scenario_test.odin) and [window/backend.odin](../../window/backend.odin#L508-L510) cover per-slot rollback, init/front/metrics failures, close during init/front/draw/close/update, update suppression after pump close, multi-frame drain, async GPU errors, drain timeout + earlier-error preservation + clock reuse on mid-drain quit, host-deferred draw, guard exclusion, off-main-thread refusal, and stale-sender checks (`delegate_window`, `note_is_window`, `ak_health_tick` with `!w.native_state.bound`). The fresh-process `ordinary` consumer scenario verifies ordinary blocking `window.run`, bidirectional guard exclusion, and Regular policy.

5. **B5 (False-positive/weak controls and missing assertions in `check.py`) — Resolved:**
   - `check_consumer_output` enforces positive `Metal API Validation Enabled` evidence on every rendering scenario and rejects stray stderr/stdout.
   - `control_milestones` verifies exact rejection reasons across all 7 altered evidence cases (`missing attempt`, `wrong close`, `GPU validation`, `memory evidence`, `missing banner`, `stray stderr`, `undeallocated witness`) plus milestone reorder and removal.
   - `control_lean` falsifies the existing named theorem `path_terminal_quit_from_live` in `Contract.lean` and verifies the exact single `decide` error at line 827.
   - `control_production` stages isolated `window/`, `metal/`, and `tests/resident_window/replay/` copies per case, canonically verifies `.deps.json` (`staged_closure`, excluding checkout `window/`), records before/after SHA-256 hashes, verifies baseline parity and distinct mutant binary, and asserts exact `(trace, row, field)` divergence across all 5 real mutations (`outstanding-retire`, `quit-dominance`, `quit-in-stopping`, `stale-native`, `override-refusal`).
   - `deps-window` passes `--forbid-tests-under .`; `control_visibility` tests all 18 private/gated symbols and `WINDOW_RESIDENT_TEST_HOOKS` in both `odin build` and downstream `odin test` modes with passing baselines; `gate_lean` clears inherited `LEAN_PATH` before Raven invocations.

---

## Non-Blocking Notes

1. **`note_is_window` visibility:** [window/classes.odin](../../window/classes.odin#L280-L282) adds helper `note_is_window(w: ^Window, note: ^NS.Notification)` without `@(private = "package")` (consistent with the existing unannotated helpers in `classes.odin`, though marking newly added internal helpers `@(private = "package")` keeps the package surface even tighter).
2. **Pre-verification worker notes:** [tests/resident_window/implementation.md](../../tests/resident_window/implementation.md#L319-L324) and [tests/resident_window/tests.md](../../tests/resident_window/tests.md#L254-L260) accurately report Retry 10 as unexecuted at authoring time; those checks have now been executed and passed by the coordinator in Attempt 10 (`.raven/resident-window-workflow.log`).
3. **Proof vs. native boundary:** As documented in `Contract.lean`, `lifecycle.qnt`, and `design.md`, Lean proofs and 3-way replay establish the abstract transition contract and its correspondence to `res_step` / `rd_*` on the fake backend, while Cocoa event delivery, Metal validation, and ObjC deallocation are verified natively by the macOS consumer scenarios.
