# Diagnostic scopes: implementation record

Implements the approved `gputest/scopes/design.md`. Nothing outside `gputest/` was edited. No git writes.

## Verification status: NOTHING WAS RUN

Command execution (mise, odin, python, compound shell) was not available to this worker. Every file below was
written with Read/Write/Edit only. **No compile, test, replay, Quint, Lean or `check.py` run has happened.** The
coordinator must run, in order:

1. `mise exec -- python -B gputest/check.py` (stages: imports and privacy, probes, Lean, Quint, native tests,
   replay, controls). Read `.raven/diagnostic-scopes-check.log` on failure.
2. Individually if needed: `odin test gputest/lifecycle`, `odin test gputest`, the consumer, `replay --guards`.

Unverified: Odin compilation of every changed file, all new tests, Lean proofs/GUARD generation (2,808 rows),
Quint generation of the directed traces, replay, control kills, and the step-index mapping in the control
diagnostics (`check.py` accepts state index `idx` or `idx-1` because the numbering of the replay's MISMATCH step
was not confirmed).

## What was implemented

- `lifecycle/lifecycle.odin`: shared `transition` gained `Scope` (None/Absent/Completed_Borrow), `scope_cmd_gen`,
  `observing_count`, operations `Diag_Target`, `Absent_Enter/Exit`, `Completed_Enter/Exit`, and outcome
  `Unsupported` (valid only for `Make_Diag`, otherwise `Bad_Input`). Guard order: identity mismatch, malformed
  Unsupported, inactive-slot shortcuts, Owner (generation/link/range), Phase if F inactive, scope exits,
  reservation Busy, operation guards. `observing_count` decrement is guarded against underflow; `Observe_Enter`
  ignores `Input.callback_nil`.
- `types.odin`, `fixture.odin`, `scope.odin`, `upload.odin`, `sample.odin`: `.Memoryless` diagnostic kind
  (`.DontCare` load/store, `Status.Unsupported` for capability, `.Unavailable` plus rollback for acquisition
  failure), `diagnostic_target`, `with_absent_quad_pipeline`, `with_completed_command`, private `Fault_Plan`
  (`capability`, `late_descriptor`, `post_retain`).
- `lifecycle.qnt`, `Readback.lean`, `replay/main.odin`: mirrored model, Lean-generated GUARD table checked by
  `replay --guards` against `lc.transition`, new snapshot fields decoded strictly.
- Tests: nine lifecycle tests, native tests in `diagnostic_scopes_test.odin`, three consumer cases
  (`diagnostic_targets`, `absent_quad_pipeline`, `completed_command`) registered in `CASES`.
- `check.py`: guard replay first, static required-test check, three new source controls
  (completed-close false success, sibling-observe false success, Unsupported misclassified) each pinned to a
  uniquely named directed trace and step; replay input controls (wrong status, garbage, missing field,
  `scope_cmd_gen` mutate/delete, new-field missing/mistyped/extra, corrupted and truncated guard rows) run only
  after clean baselines, with clean runs before and after; manifest records guard rows, guard hash, coverage,
  source hashes.

## Deviations and decisions

- Extra range checks on owner indices beyond the design were added to keep `transition` total.
- The `Release` shortcut for inactive slots changed behavior: it now applies before scope exits (needed so a
  stale handle never reaches the reservation guard).
- Fixtures expose capability/stage reporting fields so tests can assert where a rejection happened.
- Control mutations replace the shared reservation line with a false success at the guard itself, so the
  structural invariant stays enabled and only the status comparison can kill the mutant.
- Known risk: `absent_scope_cb` in the consumer writes `u.scope`; a nested call overwrites it. The consumer
  case only nests in the intended rejection path, but this was not run.

## Retries

On a failing retry read `.raven/diagnostic-scopes-check.log`, `gputest/scopes/review.md` and `tests.md`.

### Retry 1 (after `.raven/gputest-sdehr7at`, 5 failures)

The log showed everything native green (Odin tests, vectors, consumer, replay builds, probes) and exactly two
root causes. **No command could be run in this retry (every bash command, including `check.py`, needed approval
and was not granted), so both repairs below are UNVERIFIED.** The coordinator must rerun `check.py`.

1. `quint-test-directed`: all 17 tests failed with `recursion limit exceeded` in the Rust evaluator, including
   the pre-existing tests. The cause is JSON nesting depth of the compiled IR: `tCommand` had grown to ~20
   chained `else if` arms under ten `val` bindings. Fix: operation guards moved to `tCmdA` (handle, pass, open,
   end, observe_enter, observe_exit, stage) and `tCmdB` (commit, wait, take, interval, discard, close,
   absent_enter, completed_enter); `tCommand` keeps identity/owner/fixture/exit/reservation guards and
   dispatches via `isCmdA`. Guard order and semantics are unchanged (pure refactor). The two downstream
   failures ("no Lean vectors", "no Quint traces") and "baseline not clean; negative controls were not run"
   follow from these two failures and should clear with them.
2. `lean-prove`: `repeat' split` + `omega` failed (or timed out at the default heartbeats) in
   `completed_enter_ok`, `absent_enter_ok`, `reserved_close_busy`, `reserved_entry_busy`,
   `close_ok_unreserved` and `target_ok`. Fix: the operation is substituted first (`simp [..., hop]`, pruning
   impossible branches), the `Valid` facts are passed to `simp` for the two `reserved_*` theorems, then
   `split_ifs` and `omega` finish. A file-level `set_option maxHeartbeats 2000000` was added. No theorem
   statement was weakened; `exit_clears`, `exit_matches`, `target_ignores_command` and the witnesses were not
   touched. If `simp` still leaves a goal `omega` cannot close, the next step is `by_cases` on `r.imm`, `r.op`
   and `w.kPhase` explicitly.

Unchecked in this retry: Lean, Quint check/test, `check.py`, replay, controls, native tests (the previous log
had native tests passing; this retry changed no Odin source).

### Retry 2 (after `.raven/gputest-e2avy8im`, 5 failures): UNVERIFIED

Read `.raven/diagnostic-scopes-check.log`. Quint (`quint-check`, directed tests, random run, simulate), Odin tests,
vector/consumer/replay builds, consumer runs and probes all passed in that run. The only root failure was
`lean-prove` (`unknown tactic` at `Readback.lean:460,466,475,485,491,514` plus the resulting unsolved goals). The
"no Lean vectors", "no guard table" (twice) and "baseline not clean" failures follow from it.

The log is older than the current `Readback.lean` (log 22:50:51, file 22:51:00): the six proofs already use
`grind (splits := 32)` / `<;> grind` instead of the tactic that was unknown. `grind` is already used by the
committed `layout/Layout.lean`, so it exists in the pinned toolchain. I made no further change to the proofs,
statements, Odin, Quint or `check.py` this round.

No command could be run here: `mise exec -- python -B gputest/check.py`, `.raven/raven lean prove` and every other
shell command required approval that was not granted. Nothing in this round is a pass result.

Coordinator: rerun `mise exec -- python -B gputest/check.py`. If a `grind` goal remains open, split with explicit
`by_cases` on `r.imm`, `r.op`, `w.kPhase` and `w.scope`, as noted in Retry 1.

## Retry after review attempt 1 (UNVERIFIED: no command could be run by this node)

Read `.raven/diagnostic-scopes-check.log` (exit 0, 223/223 ok, from the pre-repair tree) and `gputest/scopes/review.md`.
`odin test`, `python3 scripts/odin_paths.py` and `mise exec` were each refused for lack of approval, so nothing below
was compiled or run. Do not treat any of it as a pass; the coordinator must run `mise exec -- python -B gputest/check.py`.

Blocking repairs:
1. `fixture.odin` `make_diagnostic_pass` partial rollback now releases `desc` and increments `descriptors_freed`
   before `drop_texture`, the order of `release_diagnostic_pass` and design.md:32.
2. `check.py`: STEP_CONTROLS now requires `int(m.group(1)) == idx` exactly (replay reports the ITF state index).
   `Diag_Stage` added to PRIVATE_NAMES (the type is already `@(private)`). `summary.json` now records
   `coverage_random`, `trace_paths` (directed, random, simulate) and every command record carries `env_overrides`
   next to argv and exit. Both new native tests are in REQUIRED_NATIVE_TESTS.
3. `diagnostic_scopes_test.odin` gained two tests (appended; no existing test changed):
   - `test_scopes_refuse_overlapping_operations_and_siblings`, in both scopes: `read_upload_rgba8` with a non-empty
     destination (`.Busy`, bytes and `copies` unchanged, copied fixture `.Owner`); `device_name` with a pending
     `fault.output=1` (`.Busy`, fault unconsumed inside, `.Owner` for a copied fixture, `.Allocation` after exit);
     `clear_sync` non-finite (`.Bad_Input` beats `.Busy` and a bad owner), finite (`.Owner` beats `.Busy`, valid is
     `.Busy`); sibling `with_absent_quad_pipeline`, `with_completed_command` and `observe` (`.Busy`, no invocation);
     `begin` on an unpinned sibling color and on the pinned color (`.Busy`); native counters and pins unchanged.
   - `test_scope_nil_user_sibling_observer_and_failed_exit`: nil `user` succeeds once in both scopes;
     `with_completed_command` is `.Busy` while a sibling observes; an internal exit failure (command generation
     staled inside the callback) is surfaced as non-`.Ok` and still leaves the exact saved pipeline restored and
     `gpu.ready`. The test then repairs the deliberately corrupted records before cleanup.

Non-blocking recommendations (defer-based pipeline restoration, uniform `f.gen >= f.next_gen` check, non-recursive
nested consumer callbacks) were not taken: no behavior or contract depends on them.

Compile risks to read first if the run fails: `overlap_work` assigns with `_, o.name = device_name(...)`; the
exit-failure test assumes a stale command generation makes `Absent_Exit` and `Completed_Exit` return non-`.Ok`
without clearing the reservation (it clears `f.rec.scope` itself); the `.Busy`-before-`.Phase` order for
`with_completed_command` on a recording sibling follows the existing `probe_blocked` assertions.
