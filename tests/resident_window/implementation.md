# Resident window lifecycle: implementation record

Implements the approved `design.md` (approved in `design-review.md`). **Nothing in this record was
compiled or executed by its author; see "Retry 2" for what the coordinator's own runs have shown.** Shell access in the authoring session allowed only reading, writing and
editing files (no `odin`, `mise`, `python3`, `lean`, `quint`). Every statement under "Evidence" is
therefore *what the gate checks*, not a result. The coordinator's independent runs are the first
execution of all of it, and the first compile errors are expected there. See "Unchecked commands".

## Public API

`window.run_resident(turn, user) -> Result` (`window/resident.odin`): one blocking main-thread scope for
an application that already owns an accessory `NSApplication`. The caller's `turn` callback is called once
per Idle, Live or Draining boundary and once per Ended; it pumps its own event source with a positive wait
and returns one `Resident_Request` (`Wait`, `Open`, `Close`, `Quit`). No AppKit or Metal type is exposed.
Ordinary `window.run` is unchanged in behavior (it now takes the shared run guard through `run_claim`).

## Changes

| file | change |
| --- | --- |
| `window/appkit.odin` | package-private `run_claim`/`run_release` (atomic guard shared by `run` and `run_resident`); `run` uses them |
| `window/types.odin` | optional `Backend.update` hook |
| `window/fake.odin` | `Fake_Op.Update`, `update_script`, the fake `update` |
| `window/session.odin` | `window_enter_init` split into `window_init_hook` and `window_go_live` (same behavior); the driver needs the two halves separately |
| `window/classes.odin` | delegate and notification hardening: the delegate must be the bound one and the notification object must be the owned window before any state changes |
| `window/backend.odin` | `resident_backend` (accessory-only preflight, `orderOut` after detach, `updateWindows`), `existing_app()` that never creates the app, timer identity check in `ak_health_tick` |
| `window/resident.odin` | the whole public surface |
| `window/resident_driver.odin` (`#+private`) | pure decision function `res_step` and the driver `rd_*` that perform one native effect per decision |
| `window/resident_hooks_test.odin` (`#+test`) | the gated test adapter (`WINDOW_RESIDENT_TEST_HOOKS`) the replay uses |
| `window/resident_test.odin` (`#+test`) | windowless tests of the driver on the fake backend and of `res_step` |

Decisions are made once, in `res_step` (a total function: an input that does not apply is the identity).
Admission, quit dominance, the single stop gate, the startup sequence, detach, the drain, the retirement
claim, cleanup and the single delivery of Ended are all cases of it. The driver feeds observations in a
fixed order (Submit, Stop, Fail, Native, Finish) and performs the effect bits it returns.

## Artifacts

* `Contract.lean`: independent definitions of the same transitions on naturals, the invariant, preservation by
  every primitive and every replay row, named branch theorems, and constructive paths (`decide +kernel`).
* `Eval.lean`: IO driver printing every column of every row.
* `lifecycle.qnt`: the Quint model, the `safe` invariant (state invariant plus transition invariant) and 12
  directed `run` tests with their own postconditions.
* `replay/replay_test.odin` (`#+test`): runs the traces against production (`res_step` through `rd_*` on the
  fake backend), printing all 37 columns, observed from the Window, the fake's ledger and the hook probe.
  It is built with `-define:WINDOW_RESIDENT_TEST_HOOKS=true`; without it the test fails explicitly.
* `consumer/`: the finite native consumer (real `status_item`, `window` and `scene_paint`) with an in-process
  user (`driver.odin`: menu clicks through `performActionForItemAtIndex:` on the menu found via
  `NSMenuDidAddItemNotification`, `performClose:` on the uniquely titled window). Five scenarios, each in a
  fresh process: `reopen`, `menu_close`, `idle_quit`, `rejected`, `cycles`.
* `check.py`: the executable gate.

## What `check.py` verifies (design, not results)

1. tools: Odin dev-2026-12, Quint 0.35, Lean, local `.raven/raven`.
2. hygiene: package closure with `deps.py` (window requires `metal`, forbids `vendor/raven`, tests, status_item,
   scene_paint); no native type in `resident.odin`; no nested loop call and no pump in the driver; Lean has no
   forbidden token and every required theorem exists.
3. Lean: `.raven/raven lean prove` with the axiom audit and warnings as failures, the audited olean, and
   `lean --run Eval.lean` on every trace.
4. Quint: typecheck; `quint test --backend rust --out-itf` of the 12 directed runs; two seeded
   `quint run` sets (40 traces x 60 steps each) of `safe`.
5. Replay: the Lean rows must equal the Quint ITF rows, and the production rows (debug and speed builds) must
   equal the Lean rows, in all 37 columns (including the previous-value and effect columns); the first
   divergent column is named.
6. Consumer: debug and speed, `MTL_DEBUG_LAYER=1` (plus shader validation), tracking allocator, milestones in
   exact order, settled GPU evidence for every successful attempt, no memory or validation diagnostics.
7. Negative controls, each with a baseline pass first: a false Lean theorem; a corrupted ITF effect; mutated
   production decisions (outstanding-work gating, Done absorbing, stale native identity, backend-override
   refusal) that must diverge in a named column; a reordered and a removed milestone; an injected allocation
   leak in the consumer; visibility probes of private and gated symbols (`res_step`, `Driver`,
   `resident_backend`, `resident_test_step`, `g_run_active`).

## Known gaps (stated, not hidden)

* The consumer does not install dealloc witnesses for `NSWindow`, `MTKView`, the delegates or the menu. It
  checks that no window of the unique title remains and that the tracking allocator is clean; release of the
  native objects is verified by the per-attempt `Release` ledger of the fake backend in the replay, not by
  `dealloc` observation of the real objects.
* The replay compares Lean and Quint ITF rows to production through trace text files (`T`/`R` lines) rather
  than a `q.Model` selector replay from `vendor/raven/quint-odin`. The rows are the same observations.
* The Metal-validation control is the injected memory error only; no deliberate Metal validation error is
  injected.
* The injected leak control and the other mutation anchors are exact-text edits; they fail loudly if the source
  changes.

## Retry 1: first coordinator run

The coordinator run (`.raven/resident-window-workflow.log`) passed tools, `deps-window` and the debug and speed
`window` package builds, then failed at `lean-prove` (timeout after 300 s). The partial log showed two real errors:
`zero_inv` and `boundary_inv` used `unfold ...; decide`, and the `Decidable` instance for the unfolded 40-conjunct
`Inv` could not be synthesized (instance size limit), after which elaboration of the case-split lemmas ran out
the budget. Changes, none weakening a check:

* `Contract.lean`: `zero_inv` and `boundary_inv` are proved with `simp [Inv, ...]` (no instance search); the four
  `simp [...]` followed by `omega` scripts became `simp [...] <;> omega` so they do not fail when `simp` already
  closes the goal. No theorem statement, definition or required theorem name changed.
* `check.py`: `OTHER_TIMEOUT` 300 -> 900 s. The Lean proof is ~25 `repeat' split; simp_all [Inv]` lemmas over a
  25-field state and legitimately needs more than 300 s on first elaboration. Native consumer timeouts
  (`NATIVE_TIMEOUT`) are unchanged.

In this retry the shell refused `lean`, `.raven/raven` and `python` invocations (approval required), so the fixes
were made by reading the log and source only. **The Lean file was not recompiled and nothing after `lean-prove`
(Lean eval, Quint, replay, consumer, controls) has ever executed.** Expect further first-run errors there.

## Retry 2: second coordinator run and current state

The second coordinator run (`.raven/resident-window-check.log`, evidence `.raven/resident-window.rbv1q21n`) again
failed only at `lean-prove` (exit 1, no timeout). Its log (`logs/008-lean-prove.log`) was produced from a
`Contract.lean` that had no `maxHeartbeats` option (the errors cite the 200000 default). Its errors were: `by omega`
terms nested inside `first | ...` alternatives (an error inside a nested `by` is logged, not backtracked, so a wrong
alternative failed the file), `simp` arguments reported as unused (warnings are errors), and `whnf` heartbeat
timeouts on the case-split lemmas.

The `Contract.lean` now in the tree already contains the repair for these (file-level `maxHeartbeats`/`maxRecDepth`,
`simp only [Inv] at h ⊢` followed by `grind` per primitive, `inv_choice` for the opcode tree, no `omega` terms inside
`first`). It is byte-identical to the copy the coordinator's investigation directory
`.raven/co-inv.BwaClU8K/Contract.lean` proved. That directory's `prove-rows.log` reports
`axiom audit ok ... (270 declarations, 172 theorems, only propext/Classical.choice/Quot.sound)`, which exceeds the
44 theorems that `check.py` requires, and its `replay.log` reports `lean-eval-all`, the debug and speed replay builds
and runs all exit 0 with `rows_compared_lean_quint: 2491`, `rows_compared_production_debug: 2491` and
`rows_compared_production_speed: 2491`. The native consumer scenarios (`reopen`, `cycles`, ...) and the `window`
and consumer unit tests were run by the coordinator earlier (`.raven/co-resident.w2GWtT8T/*.log`): milestones in order,
Metal API and GPU validation enabled, `checks_failed=0`, 82 window tests and the consumer unit test successful.

In this retry the authoring shell again refused every command (`lean`, `.raven/raven`, `python3`, `shasum`), so no
source was changed: the failure in the last gate run is already fixed in the tree and was not re-run by this author.
No check was weakened.

## Unchecked commands

Not executed by this author in any session (the evidence above is the coordinator's investigation, not an
end-to-end `check.py` pass on the final tree; that is the first thing the next coordinator run must produce):
`odin build/test` of `window`, `tests/resident_window/replay` and `tests/resident_window/consumer`;
`.raven/raven lean prove|olean`, `lean --run`; `quint typecheck|test|run`; `python -B tests/resident_window/check.py`;
`mise run build:raven`, `verify:packages`, `test:window`, `test:status-item`; the native consumer itself.

## Coordinator verification after the first two Lean runs

The failed run resident-window.rbv1q21n started before the revised Contract.lean.
Do not restore the old inv_pQuit/omega proofs. The current invariant bounds
det, initE and begun and excludes submissions before begin. The startup and
completion effects require actual callback admission. Tests include reduced
counterexamples from seeds 20261216 and 20261217. A write to the fake GPU
completion ledger requires an outstanding submission. A stale close cannot
reach a detached delegate. The public window and Metal APIs are unchanged.

Lean warning-as-error elaboration and Eval.lean compilation passed. The updated
Rust Quint run produced 14 directed and 80 random traces, with all 19 operations.
All 2,491 replay rows match the Lean oracle and production debug executable.
See .raven/resident-window.wyqsf82t and .raven/resident-window.uhvqcz97 in
the candidate checkout. Full verification including mutation controls is pending.

## Retry 3: third coordinator run

The third run (`.raven/resident-window-workflow.log`, evidence `.raven/resident-window.57n1ktla`) passed every
gate through the consumer scenarios, the Lean control and the ITF control, and the baseline of the first
production control. It failed at `control-outstanding-retire-mutated: exit 0 (expected failure)`.

Cause (a gate bug, not a production bug): the replay executable only prints observed rows and exits 0; the
comparison with the Lean oracle happens in `check.py`. `control_production` wrongly required the mutated
process itself to exit non-zero. The mutation *was* detected: in
`logs/042-control-outstanding-retire-mutated.log` the `outstandingBlocksRetireTest` row 13 `retire` reaches
`ph=5` (Retiring) with `out=1`, where the oracle and the baseline log (`040`) stay at `ph=4`.

Change (no check weakened): `check.py` `Harness.run` accepts `expect_fail=None` (exit status not asserted;
timeout and kill-by-signal handling are unchanged for `False`), and `control_production` runs the mutated replay
with it. The control still raises unless the Lean/production row comparison finds a first divergent column
inside the case's named field set (for this case `ph`, `retires` or `out`), or the row count differs.
No other source changed.

Not executed by this author (shell refused `python3`/`lean`/`odin`): the edited `check.py` was not re-run or
syntax-checked; the other three production controls (`done-absorbing`, `stale-native`, `override-refusal`) and
everything after them (`control_milestones`, consumer leak, visibility probes, the final pinned-source check)
have still never executed, so a first-run failure there is possible. The coordinator's `check.py`, `build:raven`,
`verify:packages`, `test:window` and `test:status-item` runs remain the authority.

## Retry 5: `done-absorbing` control (gate run after verify attempt 4)

The last gate run (`.raven/resident-window-check.log`) passed everything up to the production controls and failed
with `control done-absorbing: the mutation was not detected by any column`. Cause (a gate bug, not a production
bug): the mutation removed the `if s.ph == .Done { return }` guard at the top of `res_step`. That guard is
redundant, since every case already tests the phase (`Turn_*` need Idle/Live/Draining, `Ended_Reply` needs Ended,
the session inputs need `res_in_session`, `Leave_Cb` needs depth 1), so the mutant is behaviourally equivalent and no
trace can distinguish it. No production source changed; the guard stays as defence in depth.

Change (no check weakened): `check.py` now mutates the behaviour that makes `Done` reachable after `Ended`
(`Ended_Reply` with a latched quit: `if s.quit {` -> `if false {`, so the app returns to Idle instead of Done). The
baseline still has to reproduce the full Lean trace first; the mutation must then diverge in `ph`, `fx`, `quit` or
`ended` (expected first column `ph`).

Not executed by this author: the shell refused `mise exec -- python -B tests/resident_window/check.py`, so the edit was
not run. The remaining controls after `done-absorbing` (`stale-native`, `override-refusal`, milestones, consumer
leak, visibility probes, pinned-source check) have not executed in any recorded run. The coordinator's
`build:raven`, `check.py`, `verify:packages`, `test:window` and `test:status-item` runs remain the authority.

## Retry 6: `negative-resident_backend` visibility probe (gate run after verify attempt 5)

The last gate run (`.raven/resident-window-check.log`, evidence `.raven/resident-window.itj3zq1q`) passed everything
through the production controls and failed at `negative-resident_backend: exit 0 (expected failure)`: an external
package could take `&win.resident_backend`, so the production resident backend table was part of the public surface.
That is a real production defect, not a gate bug (the design says no backend or native surface is exposed).

Change (no check weakened): `window/backend.odin` marks `resident_backend` `@(private)` (package-private). Its only
users, `resident.odin`, are in the same package; no other file references it. The probe is unchanged and must now see
an `undeclared`/`private` diagnostic naming the symbol.

Not executed by this author: the shell refused `odin`, `python3` and `mise`, so neither the `window` build nor
`check.py` was re-run. Controls after the visibility probes (`res_step`, `Driver`, `resident_test_step`,
`g_run_active` follow `resident_backend` in the probe order and have not run in any recorded gate pass) and the
final pinned-source check remain unexecuted; the coordinator's `check.py` run is the authority.

## Retry 7: `verify:packages` rejected a test source in production

The last gate pass (`.raven/resident-window-workflow.log`) got through `check.py` with `RESULT PASS` and exit 0, then
`verify:packages` failed with `test source in production window/resident_test.odin`. `deps.py` treats any `*_test.odin`
file that the production `window` entry package compiles as a violation. Every other test file in `window/` carries
`#+test`, and `resident_test.odin` did not.

Change (no check weakened): added `#+test` as the first line of `window/resident_test.odin`. A grep over
`window/*_test.odin` and `tests/resident_window/*/*_test.odin` found no other `*_test.odin` without the tag.

Not executed by this author: the shell asked for approval of `mise run verify:packages`, so I did not run it. The
`test:window` run is also not confirmed, because the file is now compiled only under `odin test`. Production `window`
code does not reference its symbols, but the coordinator's `verify:packages` and `test:window` runs are the authority.

## Retry 8: response to review.md (five blocking findings)

**Nothing below was compiled or executed.** The shell for this attempt and for every worker refused `odin`,
`mise`, `python3`, `lean`, `quint` and `.raven/raven` (approval required), so all edits were made by reading and
hand-tracing. The coordinator's `build:raven`, `check.py`, `verify:packages`, `test:window` and `test:status-item`
runs are the first execution; first-run compile or proof errors are possible in every item.

* **B1 (quit dropped while Stopping).** `res_step` in `window/resident_driver.odin` accepts `Turn_Quit` at depth 0
  in `Stopping` (it latches `quit` only; reason, failure and phase are unchanged; Wait/Open/Close stay no-ops).
  `pTurn` in `Contract.lean` and `lifecycle.qnt` has the same guard; `inv_pQuit` allows `ph = 3`. New theorems
  `quit_in_stopping_latches`, `stopping_ignores_nonquit_turns`, `path_quit_in_stopping`; directed trace
  `quitInStoppingLatchesTest`; driver-level tests in `window/resident_scenario_test.odin` (native close, hook close
  and failure, with and without outstanding GPU work, must end the run).
* **B2.** Consumer `on_draw` uses `window.current_metrics(w)` and forwards the frame unchanged; `check_hygiene`
  rejects `Frame` field reads in `consumer/` (with `control_frame_hygiene`).
* **B3.** `consumer/driver.odin`: dealloc witnesses for NSWindow, MTKView, GekkoWindowDelegate,
  OdinMTKViewDelegate and NSMenu, checked after a bounded final pump; per-turn visibility, accessory policy,
  unchanged delegate and `!isRunning`; `on_close` accounting; `take_overflow`; exact event handle/revision/id; a
  benign event posted while closed (`closed_event_sent`); `si.update` moved out of `on_event`; menu released before
  update/detach; allocator restored before the tracker is destroyed. New scenario `ordinary` (blocking `window.run`
  in a fresh process, guard exclusion, Regular policy afterwards).
* **B4.** `lifecycle.qnt`: guided random `step` so random traces target all phases (including Live and Retiring),
  13 new directed runs (startup drain with outstanding work, ended_reply args 0-3, Idle(max) Wait/Close/Quit,
  Live+Open, Draining turns, requested-then-native close, async GPU failure, Ended after latched Quit);
  `check_random_coverage` in `check.py`. `replay/replay_test.odin` now uses `vendor/raven/quint-odin` (`q.Model`)
  over positional ITF argv paths with 13 negative malformed-ITF cases. New window tests are in
  `window/resident_scenario_test.odin` (`#+test`); `ak_health_tick` also requires `w.native_state.bound`.
  Not testable windowlessly and so not claimed: entry refusals needing a real NSApp (missing app, non-accessory,
  isRunning), the `run_resident`-then-`run` nesting direction, and out-of-order completion (GPU accounting is
  counter-only).
* **B5.** `check_consumer_output` requires `Metal API Validation Enabled` and rejects stray stderr/stdout;
  `control_milestones` asserts a specific message per control and adds missing-banner, memory-evidence, stray-stderr
  and witness controls; `control_lean` falsifies the existing `path_terminal_quit_from_live`; `control_production`
  stages `window/`, `metal/`, `replay/` per case, checks `.deps.json`, records before/after hashes and the expected
  trace/row/field, with a real quit-dominance mutation replacing `done-reentry`; `deps-window` passes
  `--forbid-tests-under .`; `control_visibility` also probes downstream `odin test` mode and the remaining gated
  symbols and flag; `gate_lean` clears `LEAN_PATH` for Raven.

Known risks for the first run: the ObjC super/association foreign block and menu dealloc timing in the consumer;
Quint `any`/`flatten` syntax; the new Lean theorems and `inv_pTurn`'s `omega`; `@(init)` ordering in the replay;
hand-counted row numbers in `control_production`.

Unexecuted: every command listed in "Unchecked commands" above.

## Retry 9: replay build failure (verify attempt 8)

Evidence: `.raven/resident-window-workflow.log`, run `.raven/resident-window.kh4_k_ey`. `build:raven` passed. `check.py`
passed 14 steps (versions, `deps-window` with `--forbid-tests-under .`, both package builds, Lean prove/olean with 177
theorems, Quint typecheck, 27 directed traces, 80 random traces and the Lean evaluation of 3,566 rows). The random traces now
reach phases 0 to 7, including Live and Retiring, and the Lean and Quint rows agree. It then failed at step 15,
`replay-build-debug` (exit 1):

    replay_test.odin(42:1) Error: @(init) procedures must be declared as "contextless"

Cause: a real compile error in the blind Retry 8 rewrite of `tests/resident_window/replay/replay_test.odin`. The
`@(init)` argv saver `replay_save_args` was a plain `proc()`.

Change: `replay_save_args` is now `proc "contextless" ()`. It only reads `os.args` and writes the two package globals
`g_paths` and `os.args`, so it needs no context. I made no other change and weakened no check. I also re-read the rest of
the runner against `vendor/raven/quint-odin/replay.odin` (`q.Model`, `q.Row`, `q.integer`, `q.replay`) and against
`window/resident_hooks_test.odin` (`Resident_Harness.ready`, `resident_test_reset/step/observe/destroy`). I found no
further signature or field mismatch.

Not executed by this author: the shell refused `odin`, `python`, `mise` and `lean` (approval required), so the fix was not
compiled. Everything after `replay-build-debug` has never run in any recorded gate pass. That covers the replay run and
its 13 malformed-ITF negatives, the Odin/Lean row comparison, the speed-mode replay, the production mutation controls, the
consumer builds and native scenarios in debug and speed, the Metal validation and memory checks, `control_milestones`,
the visibility probes and the final pinned-source check. The row numbers and diagnostics in `replay_negatives` and
`control_production` were hand-counted. The coordinator's `build:raven`, `check.py`, `verify:packages`, `test:window`
and `test:status-item` runs are the first real execution of these parts. A first-run failure in any of them is possible.

## Retry 10: consumer build failure (verify attempt 9)

Evidence: `.raven/resident-window-workflow.log`, run `.raven/resident-window.ge4aqm6h`. `build:raven` passed. `check.py`
passed 45 steps: tools, `deps-window` with `--forbid-tests-under .`, Lean prove/olean (177 theorems), Quint typecheck, 27
directed and 80 random traces (phases 0 to 7 reached), Lean evaluation, the debug and speed replay builds and runs, all 13
malformed-ITF negatives in both modes, and `lean-eval-controls-base`. It then failed at `consumer-build-debug` (exit 1):

    consumer/driver.odin(40:23) Error: Redeclaration of foreign procedure 'objc_msgSendSuper' with different type signatures
        (core/sys/darwin/ObjectiveC/objc.odin:103)

Cause: a real compile error in the Retry 8 dealloc witness. A private `foreign` declaration of `objc_msgSendSuper` clashed
with the one in `core:sys/darwin/ObjectiveC`. The tree already had that declaration removed when this retry began, with
`imp_sentinel_dealloc` calling `ObjC.objc_msgSendSuper` directly.

Change (no check weakened): `imp_sentinel_dealloc` now uses the pattern `status_item/native.odin` already compiles. It builds
an `ObjC.objc_super` with `NSObject` as the super class, casts `ObjC.objc_msgSendSuper` to `proc "c" (^ObjC.objc_super,
ObjC.SEL)`, and calls it. The dead `g_nsobject` global is removed. I also re-read `consumer/main.odin` and the rest of
`consumer/driver.odin` against the `window`, `status_item`, `ui` and `scene_paint` signatures: `current_metrics`,
`native_window`, `native_view`, `Host.on_close`, `take_overflow`, `dispatch_one`, `pump_once`, `Handle.lifetime`,
`ui.window_close` and `run`/`run_resident` all exist as used. I found no other mismatch.

Not executed by this author: the shell refused `odin`, `mise`, `python3` and `lean` (approval required), so the fix was
not compiled. Everything after `consumer-build-debug` has never run in a recorded gate pass. That covers the consumer
speed build, the native scenarios in debug and speed with Metal validation and memory checks, the dealloc witnesses,
`control_milestones`, the production mutation controls, the visibility probes and the final pinned-source check. The
coordinator's `build:raven`, `check.py`, `verify:packages`, `test:window` and `test:status-item` runs are the first real
execution of these parts. A first-run failure in any of them is possible.
