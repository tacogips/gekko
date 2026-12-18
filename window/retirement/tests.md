# Retained window retirement test evidence

Executable evidence is produced by
`python3 -B .riela/workflows/window-retirement/verify.py`, which writes the
complete log to `.raven/window-retirement-verify.log` (prove gate:
`.raven/window-retirement-prove.log`). The verify step runs, in order: the
Lean axiom audit, Quint typecheck, the dependency-closure check for the
consumer, `odin test window/retirement` and main-thread `odin test window -define:ODIN_TEST_INLINE=true`
under `-vet -o:none` and `-o:speed` with bad-memory allocation checks, the
consumer under `MTL_DEBUG_LAYER=1` in both modes, the 100-trace Quint replay
(the retirement and replay dependency closures are additionally checked
inside `controls.py` on its private copies),
(seed 12345, 60 steps) through `window/retirement/replay`, and
`window/retirement/controls.py` with a private evidence directory. It also
verifies the checkout sources are byte-identical afterwards. This file
inventories what those checks exercise; it does not pre-claim their outcome.

## Decision package tests (`window/retirement/retirement_test.odin`)

| Test | What it checks |
| --- | --- |
| `retirement_vectors_match_lean_reference` | All 1200 input tuples (`p` 0..2, `d`/`n` in {0,1,2,4294967294,4294967295}, `t`/`op`/`late`/`ready` in {0,1}) against an independent in-test reference transcribed from the Lean `step`, requiring exactly 1200 distinct inputs. |
| `retirement_delay_boundaries` | `delay` at zero budget, one ns either side of equality, past budget, the 1ms cap, maximal budget, zero slots, and negative elapsed saturating like Nat subtraction. |
| `retirement_sticky_stale_and_deferral` | Stale samples above stored debt are ignored, zero-debt deferral holds with timed preserved, expiry is sticky through release and destroy, Done is terminal, inapplicable events hold. |
| `retirement_at_most_once_over_sequences` | 200 deterministic pseudo-random 40-event streams: release at most once, destroy at most once and never before release, no effect at positive debt, and conditional discharge to Done from every reachable state. |
| `retirement_discharge_paths` | Positive-debt consent masking, then a fresh zero consent sample plus Returned reaching Done exactly once per stage. |

## Retained driver tests (`window/retained_test.odin`)

All run over the existing `Fake` backend with production frame cycles in the
loop script; completion is injected with `fake_complete`.

| Test | What it checks |
| --- | --- |
| `retained_zero_debt_done_immediately` | Done with `result_ok`, close before reconcile before release, five slot releases, stale probe for a bogus handle. |
| `retained_budget_zero_pending_until_late_completion` | Zero budget with one outstanding commit returns Pending/`Drain_Timeout`, no reconcile or renderer release while late, legacy `window_cleanup` refused, late completion then discharges, old handle stale afterwards. Targeted control for the premature-release mutation. |
| `retained_never_completing_across_turns_then_discharge` | Ten progress turns stay Pending with one partial reconcile each; a late GPU error does not overwrite the timeout. Targeted control for the missing-late-completion mutation. |
| `retained_host_deferral_at_zero_debt` | Two false reconciles at zero debt stay Pending without a timeout or any release; the third discharges. |
| `retained_gpu_error_is_first_failure` | Error completing during commit latches `.Gpu` with consistent final totals and still discharges. |
| `retained_two_commits_dispositions_in_order` | Sequences 1 then 2, both committed after synchronous completion. |
| `retained_disposition_false_paths` | Draw rejection, close inside draw, and defer inside draw each deliver exactly one false disposition, no commit, correct failure/reason. |
| `retained_nonretained_callers_see_no_disposition` | Ordinary `run` over the same hooks delivers no dispositions and the usual single close. |
| `retained_init_rejected_and_close_in_init_full_protocol` | Rejected init and close-in-init both run the full protocol (close, reconcile, release, no loop) with their recorded failures. |
| `retained_startup_rollback_at_every_slot` | Acquisition failure at each of the five slots: Done with the slot failure, zero host calls, only the acquired prefix released in reverse, native close only once View was acquired. |
| `retained_invalid_configuration_is_done_without_acquisition` | Negative and over-max budgets, missing reconcile/close/disposition hooks, and generation exhaustion are Done/`Bad_Config` before preflight; the guard survives. |
| `retained_allocation_failure_is_done` | A failing caller allocator yields Done/`Allocation` before preflight, and the next run succeeds. |
| `retained_wrong_thread_entry_and_progress` | Off-main-thread entry and progress are `Wrong_Thread` with zero payload and leave the pending owner untouched. |
| `retained_recursive_calls_are_busy_or_nested` | Reentrant progress inside reconcile is `Busy`; reentrant retained and ordinary runs are `Nested_Run`. |
| `retained_stale_handle_across_reuse_and_nested_admission` | A completed attempt's handle is stale during and after a later pending attempt; ordinary/retained admission is refused while pending; zero handle is stale. |
| `retained_impossible_counts_quarantine` | A finished count above the frozen total latches `.Submission`, sticks Pending with no reconcile/release, and (after test-only repair of the corrupted counters) discharges with the submission failure preserved. |
| `retained_injected_clock_exact_expiry_and_slot_exhaustion` | With the injected clock: expiry at exactly the budget after three 1ms sleeps, expiry by 5000-sleep slot exhaustion at 1ns per sleep under a maximal budget, and fail-closed expiry on clock regression after one sleep. Timeout control. |

## Consumer (`window/retirement/consumer/main.odin`)

Focus-neutral native run (`activate=false`, close requested in init before
fronting): forces one host deferral at zero debt, verifies `gpu.ready` and
`gpu.owns_texture` for a real `MTLTexture` on the renderer device at init,
at reconcile across the Pending boundary, and at release, retains/releases
the device around that boundary, then runs a second successful retained run
after complete retirement. The Fake scenario commits one frame, returns at
zero budget with `Drain_Timeout`, completes late via `fake_complete`, and
discharges with the timeout preserved. Progress is capped; any discrepancy
exits nonzero; `RETIREMENT_CONSUMER_OK` prints alone only at the end.

## Replay (`window/retirement/replay/main.odin`)

Drives only `start`/`step` from each row's op and arg, maintaining the
environment counters (submissions, callback enter/finish split, errors) and
previous-value columns itself. Sample bit 0 is expiry, bit 1 is consent;
decision phase maps to stage by +1 after close; `fx` derives from actual
effects and release/destroy counts accumulate from effects, never from
expected columns. Every column is compared on every row. `--directed`
replays the `lateTest` and `hostTest` witnesses through the same actions;
`--negative` requires the correct close row to be accepted and every
single-column mutation of it to be rejected.

## Controls (`window/retirement/controls.py`)

Receives a private evidence directory and copies `window/`, `metal/`, `gpu/`
and `vendor/raven/quint-odin` into it; the checkout is never written.
It then, with full per-command logs under `<evidence>/logs`:

1. Evaluates all 1200 `Retirement.vector` tuples with the pinned Lean on a
   private copy of the audited proof plus generated `#eval` lines, generates
   the same tuples independently for the Odin production step via a private
   `vector_check` program built in the copy, and requires all four numeric
   output columns identical.
2. Checks compiler dependency closure on the copy (`deps.py`):
   `window/retirement` requires only itself and forbids `metal`/`gpu` with
   its exact printed closure directory set asserted to be just
   `window/retirement`, `window/retirement/replay` requires the retirement
   package and `vendor/raven/quint-odin` with the same forbids and exact
   directory set, and `window/retirement/consumer` requires
   `window/retirement` and `window` with no test sources under `window`.
   Then runs clean builds in
   the copy: window tests, retirement tests, replay
   `--directed`/`--negative`, and the consumer.
3. Generates both directed Quint traces with
   `quint test <spec> --backend rust --match ^<name>$ --max-samples 1
   --out-itf {test}.itf.json` (exit 0 required, no fallback trace) and
   replays `lateTest` and `hostTest`; corrupts the `timed` column of the
   first post-close `sample` row of `lateTest` and requires replay to fail
   nonzero on that intended row and field.
4. Applies three targeted mutations in separate copies: treating positive
   GPU debt as zero in the initial drain (premature renderer release) must
   fail `retained_budget_zero_pending_until_late_completion`, suppressing
   the `finished` increment in `gpu_record` (missing late completion) must
   fail `retained_never_completing_across_turns_then_discharge`, and feeding
   consent regardless of the host reconcile answer at zero debt (host-debt
   bypass) must fail `retained_host_deferral_at_zero_debt`. A hang, build
   failure or unrelated assertion does not count.
5. Re-runs the window tests on a restored unmutated copy with identical
   assertions, including the preserved timeout and allocation-failure
   controls inventoried at startup.

`RETIREMENT_CONTROLS_OK` prints alone only after all of the above; failures
print `RETIREMENT_CONTROLS_FAIL` with the failing log path and exit nonzero.

## Independent test-step additions (execution pending the verify step)

Added by the test step in new files only (two further `*_independent2_test.odin`
files were added by a later test step and are inventoried below); no production
files, existing tests, `design.md`, `proofs/Retirement.lean` or `lifetime.qnt`
were modified.
The later review-fix rows in the retained-driver table (concurrent worker,
`max(u32)` counters, attach/pre-draw dispositions, post-init failures,
combined ledger, native-closed/repeated close) were added by the implement
step in the same independent file together with the review fixes in
`window/retained.odin`, `controls.py`, replay and consumer; the immutable
inputs remain untouched. None of the results below is claimed as run by
this step. The separate verify step must run, in order:

```sh
python3 -B .riela/workflows/window-retirement/verify.py
# complete log written to .raven/window-retirement-verify.log
```

Targeted reproduction of just the new tests (same `-vet -o:none` mode the
verify step uses; the verify step also runs `-o:speed`):

```sh
odin test window/retirement -vet -o:none
odin test window -vet -o:none -define:ODIN_TEST_INLINE=true
```

### Decision package (`window/retirement/retirement_independent_test.odin`)

| Test | What it checks |
| --- | --- |
| `retirement_independent_start_and_defensive_vectors` | `start` at 0, 1 and `max(u32)`; numeric phase/effect mappings; defensive vector coercions (`p` other than 0/1 maps to Done, `op` other than 0 is Returned, flag codes other than 1 are false) pinned explicitly. |
| `retirement_independent_zero_sample_expiry_and_stale_counterexamples` | Lean `deferral` boundary: an expired bit on a zero-debt sample never latches `timed` (defer or release); stale/regressing samples (debt+1, `max(u32)`) are ignored entirely including their expired bit; `remaining == debt` at `max(u32)` is not stale; consent at positive debt never releases. |
| `retirement_independent_delay_grid_properties` | Grid over budgets {0,1,999999,1000000,1000001,5000000000} x elapsed around equality/cap/max x slots {0,1,5000}: result in `[0,1000000]`, zero exactly when slots are exhausted or elapsed >= budget, otherwise positive, at most the remaining time, and equal to the cap only at/above 1ms remaining; negative elapsed saturation and negative budgets. |
| `retirement_independent_exhaustive_reachable_invariants` | BFS over every reachable (state, releases, destroys) node from `start(n)` for n in {0,1,2,3,`max(u32)`} over the full event alphabet (remaining in {0,1,2,3,`max(u32)`} x expired x ready, plus Returned): Lean Ledger counts per phase, Release/Destroy gate oracles, timed never clears, phase/debt never regress, zero/stale samples never change `timed`, and `sample(0,*,true)` + Returned discharges from every reachable state for both expired values. |
| `retirement_independent_directed_replay_traces` | Four hand-computed Quint-style traces (environment counters maintained outside `step`): two-command expiry race with early consent and stray/double Returned; zero-submission deferral where expiry at zero never latches; corrupted regressing samples replayed against honest debt; expiry bit set on the zero sample that releases. |
| `retirement_independent_replay_jump_to_zero_and_regress_after_zero` | Trace E: debt jumps 3 -> 0 between samples, a regressing sample after zero (including `max(u32)`) is stale and ignored, expiry on the releasing zero sample preserves the latched timed bit, and samples/Returned while Releasing hold. |
| `retirement_independent_releasing_debt_preserved_and_done_terminal` | Defensive unreachable states pinned directly: Releasing with nonzero debt ignores all samples and Returned destroys preserving debt/timed exactly; Done is terminal at debt 3 and at `max(u32)`. |
| `retirement_independent_delay_monotone_and_saturating` | `delay` is nonincreasing as elapsed grows over an ascending grid (including hugely negative elapsed), pinned at the 1ms cap whenever at least 1ms remains, zero at/past budget, and zero slots dominate even at hugely negative elapsed. |
| `retirement_independent_delay_exact_sleep_sequences` | Exact (not just bounded) `delay` sequences: 3ms consumed as 1ms+1ms+1ms then zero at equality; sub-millisecond remainders exact (500000ns, 1ns); exactly 1ms remaining is the cap and 1ns less is exact; zero slots after spending returns zero however much budget remains. |
| `retirement_independent_adversarial_stale_expiry_trace` | Adversarial interleaving of stale/regressing expired samples with honest ones: stale expiry bits (including `max(u32)` and post-zero regressions) never latch `timed`, only the honest positive expired sample does, and the trace still discharges through zero-debt consent. |

Second independent decision file (`window/retirement/retirement_independent2_test.odin`, added by the later test step; execution pending verify):

| Test | What it checks |
| --- | --- |
| `retirement_independent2_delay_exact_i128_oracle_grid` | `delay` against an independent i128 oracle (saturating remainder, 1ms cap, zero slots) over budgets {0,1,2,1000000,5000000000} x elapsed {-2000000000,-1,0,1,999999,1000000,1000001,4999999999,5000000000,5000000001,9000000000000} x slots {0,1,2,4999,5000,`max(u32)`}, exact equality for every cell. |
| `retirement_independent2_delay_iterated_slot_exhaustion` | Iterated driver-style sleep loop with a 1ns-per-sleep sleeper under the maximal budget: delay stays at the cap while slots remain and reaches zero after exactly 5000 sleeps at elapsed 5000ns (slot exhaustion, not budget expiry), with the one-slot-earlier boundary pinned both ways. |

### Retained driver (`window/retained_independent_test.odin`)

Own `Ind_Probe`/`Ind_Alloc` helpers; existing `retained_test.odin` untouched.

| Test | What it checks |
| --- | --- |
| `retained_independent_two_outstanding_partial_then_discharge` | Two outstanding commits at zero budget: Pending/`Drain_Timeout` with submitted=2, finished=0 and no reconcile in the initial run; after one late completion a progress turn reconciles once for partial work, ignores consent, stays Pending with timeout preserved (finished=1); after the second it discharges Done. Close/init fire exactly once across all turns. |
| `retained_independent_repeated_candidate_after_abandon` | First draw defers (disposition sequence 1, false, one abandon, no commit); the retry reuses candidate sequence 1 and commits (sequence 1, true). Pairing is by draw order, not sequence uniqueness. |
| `retained_independent_long_deferral_never_times_out` | 25 host deferrals at zero debt over 26 turns: every turn Pending with timed_out=false and failure None, no slot/renderer release, close exactly once; final consent discharges Done/ok untimed. |
| `retained_independent_max_budget_and_zero_budget_gpu_error_boundary` | `DRAIN_DEADLINE_NS` itself is accepted and discharges at zero debt; a synchronous GPU error at zero budget (elapsed >= budget) still reports `Failure.Gpu` with timed_out=false, because the zero-debt sample never latches timed and the published failure was latched first. |
| `retained_independent_impossible_completed_and_submitted_counts` | Two further quarantine variants beyond the original finished>submitted case: finished==submitted but completed+failed != submitted, and the live submitted counter moving after freeze. Both latch `Submission`, stay Pending with no reconcile/release across repeated turns, and (after test-only counter repair, as in the original test) discharge with the submission failure preserved. |
| `retained_independent_reentrancy_from_disposition_close_release` | From disposition, close and release hooks (reconcile was covered originally): nested `retirement_progress` is `Busy`, nested `run_retained` and ordinary `run` are `Done`/`Nested_Run`, nested reports carry zero owner and no timeout; the outer run still discharges Done/ok with one disposition, close and release. |
| `retained_independent_owner_identity_context_and_allocator_balance` | Across a deferral Pending gap: init/reconcile/release receive the identical non-nil renderer, the identical `user` pointer (mismatch counter stays 0), and the identical owner allocation/Window address; reconcile and release observe the allocator captured at entry even after the ambient `context.allocator` is poisoned with the always-failing allocator before the discharging turn; the counting allocator returns to outstanding=0 with allocs==frees after Done and `g_ret_owner` is nil. |
| `retained_independent_owner_sized_allocation_failure_consumes_generation` | An allocator refusing only `Retained_Owner`-sized allocations yields Done/`Allocation` before preflight with zero host calls and zero successful allocations, consumes exactly one generation (`g_ret_next` +1, never reused), leaves no owner; with the refusal lifted the same allocator serves a balanced Done/ok run (generation +1 again, outstanding=0). |
| `retained_independent_wrong_thread_precedes_stale_and_bad_config` | Off-main-thread progress with a bogus handle and with handle 0, and off-thread entry with an invalid (-1) budget, all return `Wrong_Thread` with zero payload — the thread check precedes stale and bad-config handling — and a following main-thread attempt succeeds. |
| `retained_independent_call_error_payloads_are_zero` | Stale reports for bogus and zero handles after a Done run with submitted=1 are fully zero: owner 0, no timeout, failure/reason None, all GPU counters 0, not settled. |
| `retained_independent_reentrancy_from_init_and_draw` | The remaining two hooks: nested progress from init and draw is `Busy` with a fully zero payload; bogus/zero handles from the same hooks are `Stale` (stale precedes busy); nested retained entry is `Done`/`Nested_Run`, nested ordinary and resident admissions are `Nested_Run`; the outer run still discharges Done/ok with each hook fired once. (The disposition/close/release test above additionally asserts resident refusal now.) |
| `retained_independent_mid_drain_gpu_error_precedes_expiry` | With an injected clock/sleeper and two outstanding commits under a 3ms budget, a GPU error published by the sleeper during the second sleep latches `Failure.Gpu` before expiry; the run then expires at exactly 3ms/3 sleeps with `timed_out` true, Failure stays `Gpu` (not `Drain_Timeout`), and a late ok completion discharges Done with the GPU failure preserved. |
| `retained_independent_generation_consumption_by_path` | Generation accounting: bad-budget and missing-hook refusals consume no generation and never reach preflight; a first-slot startup rollback consumes exactly one (never reused); successive pending attempts carry `gen0+2` then `gen0+3`, earlier handles go stale, and ordinary plus resident admission are both `Nested_Run` during the pending gap. |
| `retained_independent_concurrent_worker_last_access` | A real worker thread writes a plain payload, signals, and `gpu_record`s only after a main-thread progress turn taken mid-callback: that turn stays Pending with nothing released and already observes the payload at the partial reconcile; after the worker's release-RMW `finished` the owner discharges Done and reconcile/release observe the payload (42) safely. |
| `retained_independent_max_u32_pre_draw_saturation` | `submitted == max(u32)` before the draw refuses pre-draw (`Submission`, zero dispositions/draws); draining then observes `finished` `max(u32)-1 -> max(u32)` with checked totals and no overflow before discharging with `Submission` preserved. |
| `retained_independent_max_u32_post_draw_counter_refusal` | The draw saturates `submitted`; `counter_inc` after attach refuses (`Submission`, one false disposition for sequence 1, no commit), and max-total completion discharges with the failure preserved. |
| `retained_independent_frame_disposition_attach_and_predraw_paths` | `fail_attach` (`Command_Buffer`, one false disposition), stop-after-attach via a backend attach script (`Abandoned` path: one false disposition, no failure), and pre-draw `.Skip`/`.Fail` decisions each verified with zero dispositions and no draw call where required. |
| `retained_independent_post_init_failures_full_protocol` | `fail_front`, reentrant close via `front_script`, `fail_sample`, `fail_prepare`, and loop-exit-without-stop (`Loop_Exited`) each run the full retained protocol (one close, reconcile deferral Pending, release, reverse slot releases) with the first failure/reason preserved. |
| `retained_independent_combined_hook_ledger_order` | Combined ordering across hooks and the Fake ledger: Detach is already recorded when close fires, no `Close_Native`/slot release has happened at reconcile or host release, hook order is close < reconcile < release, and the ledger tail is `Close_Native` then Timer, Delegates, View, Block, Renderer. |
| `retained_independent_native_closed_and_repeated_close` | `window_native_closed` yields reason `Native_Closed` with zero `Close_Native` calls at Destroy; repeated `request_close`/`window_native_closed` (in the loop and during the Pending gap) preserve the first reason and a single close notification. |
| `retained_independent_gpu_error_on_discharging_sample_keeps_diag` | GPU-error polling order regression (snapshot acquire first, latch before applying the sample): (a) an error completing the sole outstanding command during the drain discharges Done/`Gpu` untimed with the published `fake GPU error` diagnostic; (b) the same discharge landing exactly on the budget still reports `Gpu` untimed (zero-debt expiry never latches timed); (c) an error published in the same expiring positive-debt sample (1 of 2 finished, elapsed == budget) latches `Gpu` before the timeout, stays first on the later Done, and keeps its diagnostic. |
| `retained_independent_concurrent_worker_gpu_error_discharge` | Real worker thread records an error completion (`gpu_record(..., false, "ind worker gpu boom")`) only after a mid-callback progress turn: nothing releases before its release-RMW `finished`, the payload write is observed at reconcile/release, the discharging Done keeps the earlier `Drain_Timeout` first failure with `failed=1`, `completed=0` in the snapshot. |
| `retained_independent_allocator_balance_across_pending_turns` | Counting allocator across a multi-turn deferral gap: outstanding >= 1 after the initial turn and after every Pending progress turn (owner held, no per-turn leak), exactly 0 with allocs == frees and `g_ret_owner` nil after Done. |
| `retained_independent_fresh_attempt_after_gpu_error_discharge` | A second retained run after a `Gpu`-failed Done attempt starts from a zeroed Window/owner: `result_ok`, zero submitted/failed counters, untimed, no carried-over disposition (no draw in the second attempt). |

Second independent driver file (`window/retained_independent2_test.odin`, added by the later test step; reuses `Ind_Probe` helpers from the first independent file; execution pending verify):

| Test | What it checks |
| --- | --- |
| `retained_independent2_completed_leads_finished_replay` | Replay rows for the mid-publication transient where `completed` leads `finished` (both handlers recorded ok at submitted=2, finished still 0, then 1, then 2): neither row quarantines nor releases, partial reconciles ignore consent, final totals are judged only at `finished == submitted`, and the last row discharges Done/`Drain_Timeout` with one release. |
| `retained_independent2_completion_during_reconcile_not_same_turn` | A completion published inside the reconcile callout (after the turn's positive-debt sample) does not discharge that turn despite consent: no release, Pending report already snapshots finished=1/completed=1, and only the next fresh zero-debt turn discharges. |
| `retained_independent2_long_gpu_diagnostic_truncated_at_capacity` | A 300-byte diagnostic recorded through `gpu_record` during the first drain sleep latches `Failure.Gpu` untimed with `diag_len == 256` and `result_diag` exactly 256 `'x'` bytes. |
| `retained_independent2_nil_owner_allocation_without_error` | An allocator returning `(nil, .None)` for the owner-sized allocation yields Done/`Allocation` ("retirement owner allocation failed") before preflight, consumes exactly one generation, leaves no owner, and releases the guard so the next attempt succeeds. |
| `retained_independent2_progress_never_expires_with_injected_clock` | With the injected clock advanced to 4,000,000,000,000ns during a zero-debt deferral gap under a 1ms budget, the progress turn still discharges Done/`result_ok` untimed with zero sleeps: progress turns never expire and take no new wait budget. |

Unchecked, pending the verify step: Lean/Odin/Quint builds and tests
(including all new test files, the `*_independent2_test.odin` files included,
under `-vet -o:none` and `-o:speed` with bad-memory allocation checks),
`verify.py` (log `.raven/window-retirement-verify.log`), the consumer under
Metal validation, the 100-trace replay, and `controls.py`. No pass is claimed
here; the second independent files were written with file tools only and have
not been compiled or run by this step.
