# Diagnostic scopes: tests and evidence

## Status: UNVERIFIED. No command was executed by this node.

Every shell invocation in this session (`mise`, `python3 scripts/odin_paths.py`, `.raven/raven`, compound
commands) was refused for lack of approval. No compile, test, replay, Lean, Quint or `check.py` run happened, and
no `.raven/diagnostic-scopes-check.log` was produced or read (it did not exist). Nothing below is a pass result.
The coordinator must run the commands and treat any non-zero exit or incomplete log as a failure.

No production file and no `check.py` was changed by this node. `check.py` was not edited blind: the 1,362-line
script was extended by the implementer, and a further unrun edit would add risk without evidence.

## Reproducible commands (coordinator, from the checkout root, foreground)

1. Gate: `mise exec -- python -B gputest/check.py`. Exit 0 required. On failure read
   `.raven/diagnostic-scopes-check.log`. The gate covers imports and privacy, probes, Lean (guard rows),
   Quint traces, native tests, replay, consumer, clean baselines, then negative controls.
2. Piecewise if the gate fails early: `odin test gputest/lifecycle`, `odin test gputest`, the replay
   `--guards` mode against `lc.transition`, and the consumer cases `diagnostic_targets`, `absent_quad_pipeline`
   and `completed_command`. Use the pinned toolchain through `mise exec --`, with binaries and traces under `.raven`.
3. Scratch: `root=$(python3 -B scripts/odin_paths.py)`, then `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP, TEMP.

## What the tests assert (read from `gputest/diagnostic_scopes_test.odin`)

| Test | Covers |
|---|---|
| `test_diagnostic_kinds_inspect_native_resources` | MSAA4 (private, 4 samples, `_2DMultisample`) and Memoryless (single-sample, `.Memoryless`, DontCare/DontCare) at {800,600}; `diagnostic_target` needs no command; release is idempotent; reacquire gets a newer generation; texture and descriptor counters balance. |
| `test_diagnostic_target_rejects_invalid_owners` | nil, zero, copied, stale parent/child generation, missing target, nil texture, inactive fixture, other thread (both scopes `.Owner`, no callback), `.Missing`, destroyed fixture. |
| `test_diagnostic_capability_failures_and_rollback` | `.Unsupported` consumes nothing; then each acquisition fault (`Early_Descriptor`, `Texture`, `Late_Descriptor`, `Post_Retain`) returns `.Unavailable` with the owner record, slot and counters rolled back; success afterward. |
| `test_diagnostic_argument_and_exhaustion_precedence` | bad extent beats capability; generation exhaustion beats both; boundary 16384 axes; occupied slot is `.Phase` before any capability query. |
| `test_memoryless_and_multisample_are_rejected_before_any_encoder` | target borrowed inside the observe callback; `diagnostic_pass` is `.Phase` in observation; overlay rejected (`Unavailable` / `Invalid_Target`) with zero opens/ends, unchanged pin and submits; discard precedes release. |
| `test_absent_quad_pipeline_scope_runs_observed_and_restores` | five modes (idle, overlay, observe false, observe setup failure, observe left unended): callback once, `!ready`, nil pipeline, same device/queue, every conflicting operation `.Busy`, exact pipeline restored, `ready`, scope and observing counts cleared, pin unchanged, fresh handle valid when still recording. |
| `test_absent_quad_pipeline_admission_and_precedence` | nil callback `.Bad_Input`, nil/foreign/copied/stale owners `.Owner`, empty `.Phase`, absent pipeline `.Phase`, every wrong phase, sibling-observer `.Busy`, pending faults survive refusals. |
| `test_completed_command_borrow_variants` | `.Phase` before completion and after GPU error, `handle == nil` throughout, real retained command passed, overlay `Already_Submitted`, close/take/discard/nesting `.Busy` inside, staging/consumption/timings/pin unchanged, repeated borrows, close afterward. |
| `test_independent_fixtures_run_scopes_simultaneously` | two fixtures on two threads run the scopes and diagnostics concurrently. |

Lifecycle and replay coverage (nine lifecycle tests, directed Quint traces, 2,808 Lean guard rows) are exercised
only through `check.py`; they were not read in depth here.

## Static findings (not run, risks for the first compile)

- `test_diagnostic_target_rejects_invalid_owners` calls `destroy(&f)` explicitly and again via `defer`. This is
  fine only if `destroy` is idempotent on a destroyed fixture. Check it.
- `testing.expect_value(t, f.fault.texture, 1)` and `f.fault.command, 1` compile only if those fields have a type
  an untyped constant converts to (an integer). `Fault_Plan` fields set as `texture = 1` suggest so.
- `Overlay_Ctx` has a field `target_ok`. `Blocked` also has `target_ok` (a different struct) and a proc `target`
  is called as `target(...)`; no shadowing is expected, but a compiler diagnostic would show it.
- `check.py` accepts trace step index `idx` or `idx-1` for the control diagnostics (implementation.md). That is
  weaker than pinning one index. Tighten it to the one correct value once the first clean run shows how replay
  numbers steps.
- Known open risk from implementation.md: `absent_scope_cb` in the consumer writes `u.scope`, so a nested call
  overwrites it.

## Not independently verified

Compilation, all test results, Lean proofs, Quint traces, replay agreement with `lc.transition`, whether the three
new source controls kill their mutants, consumer behavior, and the cross-thread cases on real Metal. Do not report
any of these as passed until `mise exec -- python -B gputest/check.py` exits 0 with a complete log.

## Round 2 (after the Quint and Lean repairs): still UNVERIFIED

Read `.raven/diagnostic-scopes-check.log` (run dir `.raven/gputest-sdehr7at`). The repairs were reviewed by reading
only. `mise exec -- python -B gputest/check.py` and `mise exec -- quint test gputest/lifecycle.qnt` were both
attempted from this node and refused for lack of approval. The log on disk is the pre-repair run, so it
shows nothing about the repairs.

Pre-repair log, which is evidence for the earlier code only:
- Passed: Odin tests (`test-gputest-*`, `test-gputest-lifecycle-*`), vector, consumer and replay builds, all
  consumer runs (list, run, nodebug, unobserved, oracle) under both optimization modes, and the nm/otool/strings probes.
- Failed: `lean-prove` (six theorems), `quint-test-directed` (17 of 17 died with `recursion limit exceeded`).
  The "no Lean vectors", "no Quint traces" and "baseline not clean" failures followed from those two.

Static review of the repairs:
- `gputest/lifecycle.qnt`: `tCommand` now dispatches to `tCmdA` (handle, pass, open, end, observe_enter,
  observe_exit, stage) and `tCmdB` (commit, wait, take, interval, discard, close, absent_enter, completed_enter)
  through `isCmdA`. The two groups together cover every operation that `tCommand` handled. The owner,
  exit and scope-busy guards stay in `tCommand` before dispatch, so guard order is unchanged. Maximum `else if`
  depth per function is 8, down from about 20. This is a plausible fix for the recursion limit, but it is
  not confirmed until Quint runs.
- `gputest/Readback.lean`: the six failing proofs now substitute the operation first. `set_option maxHeartbeats 2000000`
  sits at line 453, before the first repaired theorem. No theorem statement changed. Whether `raven lean prove` accepts the option
  and whether any goals remain open is unknown.

Commands to run (coordinator, foreground, checkout root):
1. `mise exec -- python -B gputest/check.py > .raven/diagnostic-scopes-check.log 2>&1; echo $?`. Exit 0 is required.
2. On failure, read the `[FAILED]` stage logs named in `.raven/diagnostic-scopes-check.log`. Stage order:
   `lean-prove`, `quint-check`, `quint-test-directed`, Odin tests, builds, consumer, replay, then negative controls.
3. If Lean still fails, split the six proofs with explicit `by_cases` on `r.imm`, `r.op` and `w.kPhase`.
   If Quint still fails, split `tCmdB` further, for example the scope entries into their own function.

Do not report any gate as passed until that exit status is 0 and the log is complete. Production code and `check.py`
were not changed this round.

## Round 3: still UNVERIFIED (shell refused again)

`mise exec -- python -B gputest/check.py` was refused for approval (single command, no compound). The
log on disk (`.raven/diagnostic-scopes-check.log`, 22:57, run dir `.raven/gputest-e2avy8im`) predates
the current `Readback.lean` (22:51 file edit vs earlier prove run) and shows the pre-repair state:
six `unknown tactic` errors in `lean-prove` (Readback.lean lines 460-514), which caused "no Lean vectors",
"no guard table" and "baseline not clean". Odin tests, builds, consumer runs and probes passed in that run.

No production code, proofs, Quint, replay or check.py changed this round. Nothing here is a pass.
Coordinator: run `mise exec -- python -B gputest/check.py > .raven/diagnostic-scopes-check.log 2>&1`
in the foreground; require exit 0 and a complete log. If `grind` is unavailable or leaves goals open,
fall back to explicit `by_cases` on `r.imm`, `r.op`, `w.kPhase`, `w.scope`.

## Round 4 (after the review repairs): gate NOT RUN, only statically read

Shell execution was refused again from this node. `mise exec -- python -B gputest/check.py` needs approval that was not
granted, and compound commands are blocked. No Odin, Lean, Quint, replay or Metal check ran for the round-4 edits.

Evidence on disk, and what it covers:
- `.raven/diagnostic-scopes-check.log` (23:15, run dir `.raven/gputest-7p80ukc8`) ends with `GPUTEST CHECK PASSED`,
  exit 0, 223/223 checks. It was produced before the round-4 edits (`review.md` is dated 23:20, `implementation.md` 23:23).
  It is evidence for the earlier source only. It is not a pass for the current tree.

Static reading of the three review blockers against the current files:
1. `fixture.odin:324-331`: on `st != .Ok` the descriptor is released and `descriptors_freed` is incremented before
   `drop_texture`. This matches `release_diagnostic_pass` and `design.md:32`.
2. `check.py`:
   - the step control compares `int(m.group(1)) != idx` exactly (line 1068, no `idx - 1`);
   - `Diag_Stage` is in the private-name list (line 172);
   - `summary.json` gets `coverage_random` (1352) and `trace_paths` (1353), and each command record carries
     `env_overrides` (132).
3. `diagnostic_scopes_test.odin` has `test_scopes_refuse_overlapping_operations_and_siblings` (line 1302) and
   `test_scope_nil_user_sibling_observer_and_failed_exit` (line 1407). Both appear in the static required-test
   list in `check.py` (lines 48-49).

Static review of the exit-failure test (`scope.odin`, lines 53-119):
- The callbacks add 7 to `k.rec.gen`. The exit transition is built from the saved `cmd_gen`, so it should fail on
  a generation mismatch and return non-`.Ok`.
- `scope.odin` restores `f.renderer.pipeline` before the exit transition, so the pipeline assertion does not
  depend on the exit result.
- If the exit transition instead ignores the generation, `st != .Ok` fails. That is the first compile-and-run risk.
- The test then repairs `k.rec.gen`, `f.rec.scope` and `f.rec.scope_cmd_gen` by hand. If the failed exit also
  moved `k.rec.phase` or the pin, the final `discard`/`close` and `expect_balanced` would fail.

Unverified, in the order the gate runs them: Odin compilation of the new tests and the `fixture.odin` change,
Lean proofs and guard rows, Quint directed/random/simulate, replay, native tests under both optimization modes and
`MTL_DEBUG_LAYER` values, consumer cases, and whether the tightened step control still kills its three mutants.

Reproduce (coordinator, foreground, checkout root; require exit 0 and a complete log):
    mise exec -- python -B gputest/check.py > .raven/diagnostic-scopes-check.log 2>&1; echo $?
On failure read the `[FAILED]` stage logs named in the log. For a failing exit-failure test, check what
`Absent_Exit`/`Completed_Exit` does on a generation mismatch in `gputest/lifecycle/lifecycle.odin`.
