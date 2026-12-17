# Pixel pass — independent test audit

Scope: [.riela/workflows/pixel-pass/README.md](../../.riela/workflows/pixel-pass/README.md)
verification contract, the latest integrated diagnostics, and a static audit of
every stage after the reported `debug` failure. Per this worker's instructions
no executable tests were run here (reads/edits only); Metal execution of the
seams-on private cases, native readback, controls, benchmark, and the full
`check.py` evidence run remains with the independent verify command. Nothing
below reuses stale evidence for approval.

## Evidence inspected (stale, for diagnosis only)

- [.raven/pixel-pass-check.log](../../.raven/pixel-pass-check.log):
  provenance, lean, vectors, quint, two-pool/scoped witnesses, scoped
  directed cases, scoped/two-pool random, replay, and python all ran; then
  `pass verification: FAIL: debug command exited 1`, overall exit 1.
- `.raven/pixel-pass.se_b0eb4/debug.log`: decisions (47 tests) and gpu
  (1 test) passed; the seams-on private run printed only
  `PASS_CASE pre_issue_sibling`, then failed at `pass_test.odin:351,416,489,570,653,691`
  and finished 1 test failed, exit 1.
- `.raven/pixel-pass.se_b0eb4/python.log`: `Ran 85 tests` / `OK` and
  `Ran 24 tests` / `OK` (pre-fix counts; see the count update below).
- `.raven/pixel-pass.se_b0eb4/replay.log`: scope, pool, scoped-pool, and
  scoped two-pool replays passed in debug and speed.
- `.raven/pixel-pass.se_b0eb4/incomplete.log`: `pass verification: FAIL: debug command exited 1`.

## Root cause confirmed

In [pass_test.odin](../pass_test.odin) `test_pass_private`, the scalar section
overwrote the globals with synthetic `.Body` state
(`pass_state = {phase = .Body, active_serial = 7}`, then `:9`, then `:10`) and
restored the saved Idle state only in a `defer` at test end. Every real
`with_pass` case therefore entered `dec.pass_reserve` with
`phase == .Body` and was rejected `.Busy` before any native work, matching
the six failing expectations exactly.

The fix now in the tree restores `pass_state = saved`, `pass_cell = 0`,
`scope = {}` immediately after the last synthetic overwrite and before
`pass_opening_failure_cases(t)`. `saved` was captured after
`pass_issue_failure_case` left the pass Idle, so `pass_reserve` succeeds and
clears `first_error` on the next reservation.

The simultaneous-failure case now scopes its two leases and command
together. The deferred discard runs before either checked cancellation,
including on early returns. The alias probe starts after both tickets
have retired. The case no longer cancels the first lease twice.

## Focused regression test added

[test_stages.py](test_stages.py) gained
`test_private_source_restores_idle_before_real_cases`, which pins the source
order: last synthetic `.Body` overwrite < `pass_state = saved` triple <
first real case call. It also checks one cancellation per ticket and
the reverse cleanup order required by the pool.

[check.py](check.py) `run_python_tests` exact patterns updated accordingly:
`Ran 86 tests` (pass dir) + `Ran 24 tests` (lifetime) = 110 total. No
acceptance gate was weakened; counts remain exact-match.

## Static audit of private cases behind the first failure

Each remaining case was traced against `dec.pass_reserve`/`pass_admit`/
`pass_child_enter`/`pass_child_exit`/`pass_body_exit`/`pass_take_end`,
`pass_open`, `observe_draw`, `prepare_scoped_region`, and `apply_cancel`:

- `pass_opening_failure_cases`: reserve burns the serial before
  `pass_open`; nil descriptor `.Encoding` and attachment mismatch `.Target`
  create no encoder, nil-encoder seam `.Encoding` likewise, foreign-encoder
  seam `.Device` ends the real encoder exactly once via `pass_take_end`;
  the fresh success uses `serial_before + 2`. All consistent.
- `pass_capability_zero_case`: copied cell `.Owner`, wrong ID `.Stale`,
  nil renderer `.Owner`, and copied-cell draw `.Owner` all reject in
  `pass_admit` before `pass_native_observations` increments and without
  latching; the subsequent real paint increments it. Consistent.
- `pass_exit_damage_cases`: zeroed cell → second paint `.Stale` latched;
  nilled renderer queue → exit renderer-intact check `.Owner`; malformed
  raw paint byte 23 → normalized `.Input` latched inside `paint_in_pass`;
  malformed raw body byte 255 → `.Input` at body exit. Restoration of
  `r.queue` after `with_pass` covers the discard. Consistent.
- `pass_empty_parent_case`: empty parent paint returns `.Ok` uninvoked,
  nil painter `.Input` before skip, seam command-not-ready `.Phase`, and
  empty-clip draw `.Ok` unissued followed by wrong-owner ticket `.Owner`
  before skip; deferred Ready cancel precedes pool destroy (LIFO).
  Consistent.
- `pass_simultaneous_case`: forced `.Device` observation precedes skip with
  no draw request/call/retain change, first sibling stays Bound, second
  Ready; explicit Bound cancel succeeds because the discarded command still
  observes `NotEnqueued`; aliasing replaces `scope.target` with the lease
  texture, which passes the earlier extent/overlay rows at 8x6 and is
  rejected `.Target` at the `target == tex` row, ticket left Ready.
  Consistent.
- `pass_serial_exhaustion_case`: `max(u64)-1` → reservation succeeds at
  `max(u64)`; next reservation is `.Exhausted` with unchanged native
  observations, unchanged serial, phase Idle. Consistent.

## Static audit of readback modes 5–7 and fixture totals

Traced in [readback/main.odin](readback/main.odin) against
`pool.odin` admission (`enter`/`init`/`destroy` `.Busy` under
`tls_in_pass`, custom-allocator probe under `tls_in_pool`) and
`gputest/scope.odin` `with_completed_command` (no new command/encoder):

- Mode 5: worker-thread calls are `.Owner` at `pthread_main_np` before any
  dereference; legacy `acquire`/`draw`/`draw_region`/second-pool ops and
  `destroy` are `.Busy` inside the pass; CoreVideo release callback and the
  custom pump allocator (invoked from `init` in `run()`, outside the pass,
  under `tls_in_pool`) both observe `.Busy`; visible draw then early
  `.Input` return, deferred discard before Bound cancel releases exactly
  one command retain.
- Mode 6: foreign same-device renderer rejected `.Device` at open (wrong
  queue owns no command) and `.Owner` at paint admission without latching;
  wrong-format, missing-render-target, memoryless, multisample, 2D-array,
  texture-view, and mismatched-pixels targets all `.Target` before the
  real mixed pass; completed command via `with_completed_command` is
  `.Phase` at open and the expired borrow `.Closed` at paint.
- Mode 7: pool destroy + re-init at the same embedded address issues a new
  epoch; new ticket draws visibly first, then the pre-replacement ticket is
  `.Owner` at the ticket gate before its empty clip can skip; discard then
  Bound cancel releases one retain, pool destroyed empty.
- Totals re-derived: 9 `run()` begins + 256 matrix begins = 265 commands;
  `gt.open` only in matrix = 256 encoders; committed/readback commands
  (modes 0,1,0,4,6) + 256 = 261 submits/waits/blits; scoped begins/ends
  256 matrix + 256 legacy background + 9 run modes = 521; discarded
  commands modes 2,3,5,7 = 4. Matches [native_controls.py](native_controls.py)
  and [test_native_controls.py](test_native_controls.py) pins.

## check.py stage inventory

[check.py](check.py) `main` no longer returns unconditional failure: it runs
provenance, then lean, vectors, quint, the witness/random/replay/python
intermediate runners, debug, speed, deps, native, mutations, benchmark, and
parent, validating a fresh nonempty log after every runner, auditing render
results before parent and again before publishing, and publishing
`manifest.json` atomically (hard link, no overwrite) only with the exact
10-stage map (`lean vectors quint replay debug speed deps native mutations
benchmark` → distinct fresh relative logs), `complete: true`, and empty
`failures`/`skipped`. Negative controls for missing stages, stale/aliased/
symlinked logs, nonzero exits, missing audited output, timeouts, changed
source fingerprints, and partial-manifest preservation live in
[test_check.py](test_check.py), [test_stages.py](test_stages.py), and
[test_native_controls.py](test_native_controls.py). Static counts verified:
85→86 pass-dir methods, 24 lifetime methods, 24 parent-region methods —
matching the exact `Ran N` patterns.

Parent mapping in `run_parent` was checked against
[region/check.py](../region/check.py): folders
`vectors/{lean,vectors}.log`, `traces/{quint,replay}.log`, `debug.log`,
`speed.log`, `deps.log`, `native/native.log`, `mutations.log`,
`benchmark/benchmark.log`, plus the `Ran 24 tests … OK … exit 0` controls
tail and the `.odin/.lean/.qnt/.metal/.py` source inventory. No mismatch
found. Benchmark/mutation/native stage patterns were likewise traced to
their producers ([benchmark/run.sh](benchmark/run.sh),
[benchmark/report.py](benchmark/report.py), [lifetime/verify.py](lifetime/verify.py),
[native_controls.py](native_controls.py)); no stale expectation found.

## Remaining with the verify command

Fresh integrated execution is still required and has not been performed in
this worker: seams-on private cases in debug and speed, `gpu` tests,
deps/visibility probes, native debug+speed readback, pristine/mutant/
restored controls, mutations, benchmark paired timing, and the parent
region regression in its own fresh evidence directory. The next integrated
run must use a fresh empty `GEKKO_PASS_EVIDENCE` under `.raven`; the
`se_b0eb4` evidence above is diagnostic only and must not be reused.

## Targeted verification after the lifetime correction

Both debug and optimized builds ran the private test on the main thread
with allocation tracking and Metal API and GPU validation enabled.
Each emitted all ten case records, including simultaneous observation
failure and serial exhaustion, and finished successfully. Both Python
suites passed (86 driver checks and 24 lifetime checks). These focused
runs do not establish the integrated benchmark verdict.
