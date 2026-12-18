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
- `pass_simultaneous_case`: observe faults injected at the `observe_draw`
  predicate sites (`pass_obs_device`/`pass_obs_phase`/`pass_obs_target` in
  the device/phase/extent rows) verify `.Device > .Phase > .Target > skip`
  in fresh passes with an empty clip, with no draw request/call/retain
  change; mode 0's first sibling stays Bound and is cancelled only after
  its command is discarded. Aliasing uses a genuine `RenderTarget` texture
  created on the Direct lease's IOSurface (`alias_target`): it passes
  `check_overlay` in the body, so only the IOSurface alias row rejects
  (`.Target`, visible and clipped away), ticket left Ready.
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
  texture-view, buffer-backed, and mismatched-pixels targets all `.Target`
  before the real mixed pass; a `RenderTarget`-capable IOSurface texture
  aliasing a Direct ticket's surface opens a scope but its visible and
  clipped-away draws are `.Target` with the ticket left Ready; completed
  command via `with_completed_command` is `.Phase` at open and the expired
  borrow `.Closed` at paint.
- Mode 7: pool destroy + re-init at the same embedded address issues a new
  epoch; new ticket draws visibly first, then the pre-replacement ticket is
  `.Owner` at the ticket gate before its empty clip can skip; discard then
  Bound cancel releases one retain, pool destroyed empty.
- Totals re-derived: 9 `run()` begins + 256 matrix begins = 265 commands;
  `gt.open` only in matrix = 256 encoders; committed/readback commands
  (modes 0,1,0,4,6) + 256 = 261 submits/waits/blits; scoped begins/ends
  256 matrix + 256 legacy background + 9 run modes + 2 IOSurface alias probes = 523; discarded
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

## Deps-stage retry audit (`.raven/pixel-pass.p46pfyv0`)

The next integrated run passed provenance, lean, vectors, quint (all
witness/random stages), replay, python (86+24), debug and speed — both
seams-on private runs emitted all ten `PASS_CASE` records — then failed
`deps` at `boundaries.py:check_imports`: a direct `vendor:darwin/Metal`
import in the public consumer `readback/main.odin` (mode 6 diagnostic
targets). That evidence is diagnostic only and was not reused.

The fix in the tree (see [implementation.md §6](implementation.md:168))
moves incompatible-target construction into the exempt fixture:
`bad_target`/`bad_target_view` in [readback/source.odin](readback/source.odin:139)
own the sole Metal import, and mode 6 in
[readback/main.odin](readback/main.odin:207) loops kinds 0–4 plus the view
case through those helpers. Static re-audit this visit:

- No non-fixture consumer file (`probe/main.odin`, `benchmark/main.odin`,
  `readback/main.odin`, `readback/matrix.odin`) matches the
  `check_imports` native-import pattern; the only Metal import under
  `readback/` is in exempt `source.odin`. Fixture totals are unchanged
  (`commands=265 setup=256 readback=261 importer=523`, 9 scopes plus 2 alias probes,
  4 discarded) and still match [native_controls.py](native_controls.py:54).
- The helper bodies preserve the former mode-6 constructions one-to-one
  (wrong format, missing `.RenderTarget`, `.Memoryless`, multisample,
  2D-array, texture view with parent), so no `.Target` assertion was lost.
- `boundaries.py` closure expectations for the lifetime packages were
  traced against their imports (`decisions` only, plus
  `vendor/raven/quint-odin` for replay/pool_replay); probe/readback/
  benchmark expect the native fixture set, as in the parent region deps.

Regression test added: `test_readback_native_imports_stay_in_source_fixture`
in [test_stages.py](test_stages.py) asserts `check_imports()` passes on the
real tree, pins the fixture/consumer split and mode-6 helper calls, and
proves the gate is not vacuous by feeding it a temporary consumer tree
whose `main.odin` imports Metal (must raise). No gate was weakened.
[check.py](check.py) `run_python_tests` exact patterns updated:
`Ran 88 tests` (pass dir) + `Ran 24 tests` (lifetime) = 112 total,
superseding the 86/110 counts above. Focused execution this visit:
the new test passed, and both Python suites passed (87 and 24, `OK`);
the `pass verification: FAIL: command exited 2` line in that output is
stderr from the mocked `test_main_stops_before_parent_on_command_error`
control, not a suite failure.

## Static audit of stages after deps (never yet reached integrated)

Traced each producer against the exact `check.py` patterns; no stale
expectation found, so no stage pattern was changed:

- Native: mutation anchors in [native_controls.py](native_controls.py:15)
  occur exactly once each in `matrix.odin`/`scoped_pass.odin`; the audited
  stdout lines match `main.odin` builds and the matrix totals
  (`pixels=119680 video=512 host=768 overlap=3840`).
- Mutations: `verify.py --mutations-only` anchors in
  `decisions/pass.odin` (parent-window, source-origin) and
  `decisions/decisions.odin` (visible-retry) occur exactly once each;
  printed summaries match the `mutations` patterns, and
  `native_controls.py controls` prints the three exact-mismatch lines.
- Benchmark: `run.sh` prints the audited trailer; `test_report.py`
  rejects 18 corrupted-stream mutations plus 2 unpaired-GPU-order
  mutations (20 total) before printing the audited baseline line.
- Parent: `run_parent` folder mapping matches the region sub-check
  return values (`vectors/{lean,vectors}.log`, `traces/{quint,replay}.log`,
  `native/native.log`, `benchmark/benchmark.log`, flat
  debug/speed/deps/mutations); region Python test count is statically
  24, matching the controls-log pattern; `region_evidence` expects
  decisions=47 and pixel_buffer=32 tests, matching the declared
  `@(test)` counts (pixel_buffer: benchmark 3, optimization 7, pass 4,
  pool 17, recycled 1; the pass private test runs its scalar section
  seams-off under the parent runner).

## Remaining with the verify command

Still required and not performed in this worker: a fresh integrated
`check.py` run in a new empty `GEKKO_PASS_EVIDENCE` under `.raven`,
including deps closures/visibility builds, native debug+speed readback,
pristine/mutant/restored controls, mutations, benchmark paired timing,
and the parent region regression audited from its own fresh evidence.
The [`.raven/pixel-pass.p46pfyv0`](../../.raven/pixel-pass.p46pfyv0/deps.log)
evidence above must not be reused for approval.

## Review-fix visit: stale integrated pass, static audit, new pins

The latest [.raven/pixel-pass-check.log](../../.raven/pixel-pass-check.log)
records a fully green integrated run: `pixel_buffer/pass/check.py` exit 0
with evidence `.raven/pixel-pass.9asmx87e/` (`manifest.json`:
`complete: true`, empty `failures`/`skipped`, exactly the 10 required
stages mapped to distinct fresh relative logs), followed by the unchanged
parent `pixel_buffer` regression (`PASS`, 706s). That evidence predates
the five review-fix edits and [review.md](review.md) **rejected** it for
findings 1–5, so it approves nothing about the current tree: the source
fingerprints in its `sources.json` no longer match disk. A fresh
integrated run in a new empty `GEKKO_PASS_EVIDENCE` remains required.
Per this worker's instructions no executable tests were run here
(reads/edits only); everything below is a static audit.

### Findings 1–5 re-audited against the current tree

- **Finding 1 (exit damage / capability zero-observation):** in
  [pass_test.odin](../pass_test.odin), `damage_body` mode 3 paints with
  `ok_paint` and returns `cast(Status)d.raw` (255) directly, so
  `pass_body_exit` normalization in [scoped_pass.odin](../scoped_pass.odin)
  `with_pass` is the rejecting check; mode 4 zeroes the cell in the only
  child and returns `.Ok`, so only the exit cell-integrity check rejects
  (`.Stale`). `pass_capability_zero_case` probes `Idle` (`.Closed`) and
  `Opening`/`Painting`/`Drawing`/`Closing` (`.Busy`) plus a foreign
  non-nil renderer (`other_r = gt.renderer(&f2)`) for paint and draw,
  asserting `pass_native_observations` unchanged, then restores the
  synthetic state before the real pass.
- **Finding 2 (observe seams / aliasing):** `pass_force_observe_device`
  no longer exists anywhere in the tree. `pass_obs_device`/
  `pass_obs_phase`/`pass_obs_target` are folded into the
  `device_bad`/`phase_bad`/`extent_bad` predicates inside `observe_draw`
  in [pool.odin](../pool.odin), before each early return, so reordering
  those rows changes the result; `pass_simultaneous_case` verifies
  `.Device > .Phase > .Target > skip` in three fresh empty-clip passes.
  Aliasing uses `alias_target` — a `.RenderTarget` texture on the lease's
  IOSurface — in both the private test (asserting `check_overlay == .None`,
  distinct pointer, equal IOSurface ID) and readback mode 6 in
  [readback/main.odin](readback/main.odin) / [readback/source.odin](readback/source.odin),
  visible and clipped away, ticket left Ready.
- **Finding 3 (pool-op reentry / buffer-backed target):** readback mode 5
  requires cancel to release the buffer with reentry blocked. Destroy
  while the slot is live returns Busy without invoking the callback.
  After cancellation, destroy succeeds. The allocator independently
  probes reentry while a vacant pool is freed. Mode 6 adds `bad_target`
  kind 6, a buffer-backed texture (`buffer() != nil` asserted in the
  fixture), rejected `.Target`.
- **Finding 4 (scoped-clip vectors / closures):** `OracleScopedClip.lean`
  and `scoped_clip_vector/main.odin` emit all 14 fields (index, status,
  visible, x, y, w, h, and the six `Region_Axis` u/v fields). Family sizes
  re-derived: A 6×6×3=108, B 5×3×8=120, C 10×9=90, D 10×6×2=120, E 200,
  F slot limits (capacities 0/1/16/17 × slots 0/1/16/17/`max(u32)`, full
  grid with no omission) = 20; total exactly 658.
  [verify_scoped_clip.py](lifetime/verify_scoped_clip.py) enforces
  `EXPECTED_CASES = 658` with a complete 0..657 key inventory, and
  [check.py](check.py) requires the literal `658` for both builds.
  [boundaries.py](boundaries.py) `PACKAGES` includes
  `lifetime/scoped_clip_vector` and `lifetime/scoped_pool_consumer`, and
  `PRIVATE` includes the nine seam/counter symbols.
- **Finding 5 (temp cleanup):** [native_controls.py](native_controls.py)
  `main()` wraps its `scripts/odin_paths.py` run directory in
  `tempfile.TemporaryDirectory` (removed on success and error), with a
  regression test in [test_native_controls.py](test_native_controls.py).
  The two orphaned directories from the rejected run (`run.lzw9kouq`,
  `run.l0et4_0e` under the checkout build root) still exist; remove them
  unsandboxed exactly as recorded in [implementation.md](implementation.md) §7.
  They were not removed from this sandbox.

### New focused pin and count update

[test_stages.py](test_stages.py) gained
`test_review_findings_exit_damage_pool_reentry_and_inventories`, pinning:
the mode 3/mode 4 `damage_body` structure and mode table, the capability
phase set and foreign-renderer probes, `tls_in_pool = true` inside both
`pool.odin` `cancel` and `destroy`, mode 5 stages 1–2 and kind 6 in the
readback consumer/fixture, the boundary `PACKAGES`/`PRIVATE` additions,
and the exact-658 gate (rejecting a `\d+` regression). No gate was
weakened. [check.py](check.py) `run_python_tests` exact patterns updated:
`Ran 89 tests` (pass dir) + `Ran 24 tests` (lifetime) = 113 total. Static
method counts verified by inspection: 89 pass-dir, 24 lifetime,
47 decisions, 1 gpu, 32 pixel_buffer.

### Remaining with the verify command

Still required and not performed in this worker: a fresh integrated
`check.py` run in a new empty `GEKKO_PASS_EVIDENCE` under `.raven`,
including execution of the new pin, seams-on private cases in debug and
speed against the finding-1/2 fixes, deps closures/visibility for the two
new packages, native debug+speed readback (modes 5–7 incl. stages 1–2 and
kind 6), pristine/mutant/restored controls, mutations, benchmark paired
timing, and the parent region regression audited from its own fresh
evidence. The `9asmx87e` evidence above must not be reused for approval.

## Integration run on Apple M4, 2026-12-18

Revision `7af3f8e` combines the window branch with `a9509ef`. Neon
approved the integration harness changes. This is a scoped verification
record. The complete lifecycle workflow requires its own fresh result.

* `mise run verify:packages` passed, including the Darwin import audit
  over 171 production files.
* `mise exec -- python -B -m unittest discover -s pixel_buffer/pass -p 'test_*.py'`
  passed 90 tests. The 15 workflow fixtures accepted the two valid
  layouts and rejected the 13 invalid cases.
* Both debug and speed runs of `native_controls.py native` used Metal API
  and GPU validation. Both checked 256 matrix scenes, 119,680 pixels,
  512 video draws, 768 host draws and 3,840 overlap samples. Maximum
  channel error was one. The separate nine-mode probe checked 240 pixels.
  The two IOSurface rejection paths each opened and ended an encoder,
  without issuing a draw or retaining the command. The importer total
  was 523. Destroy refused a live slot without releasing its buffer.
  Allocator reentry on final pool destruction observed Busy.
* `native_controls.py controls` verified each clean build, detected
  the designated incorrect pixel and verified the restored source.
  Overlap failed at scene 128, pixel (6,1), channel 0 with 45 instead
  of 68. Restore failed at scene 0, pixel (8,3), channel 2 with 74
  instead of 204. Order failed at the same pixel, channel 0 with 0
  instead of 49.

To reproduce the last two checks, run from the checkout root after
`mise run build:raven` with a fresh evidence directory.

```sh
set -eu
home=$(.raven/raven home)
out=$(mktemp -d "$home/pass-integration.XXXXXXXX")
for mode in native controls; do
  mise exec -- python -B pixel_buffer/pass/native_controls.py "$mode" "$out/$mode"
done
```
## Latest visit: mode-5 stage-2 destroy probe corrected (static audit)

Latest diagnostics inspected, not reused for approval:
[.raven/pixel-pass-check.log](../../.raven/pixel-pass-check.log) and
`.raven/pixel-pass.6ZiahWXv/debug.log` — provenance through `python`
passed (including the 658-case scoped-clip differential in both builds
and `Ran 89` + `Ran 24`); `debug` failed only at the `gpu` test with
`no Metal device available` (sandbox block, exit 1, `incomplete.log`
present, no manifest), before `test_pass_private` could run. That is the
§8/§9 sandbox block, not a code failure in the stages that ran.

Auditing every stage after `debug` against its producer found one
genuine defect that would have failed the never-reached `native` stage
on the verify node: readback mode 5, stage 2 required
`pb.destroy(&probe_pool) == .Ok` with a live Ready slot and required the
release callback to fire inside destroy. But [apply_destroy](../decisions/decisions.odin)
rejects `.Busy` while any slot is non-`Vacant`, and `pool.destroy`
releases only pool obligations (cache/pipelines/device), never a live
slot's input retain — only retirement (`cancel`/`poll`) does. The probe
could never pass as written.

Fix in [readback/main.odin](readback/main.odin) (fixture only, no
production change, fixture totals unchanged — no `gt` command added):
stage 2 now requires `destroy == .Busy` and `!release_destroy_ok`
(callback unfired during the refused destroy), then `release_stage = 1`
and a `cancel` that fires the callback observing `.Busy` under
`tls_in_pool`, then `destroy == .Ok` on the vacant pool. Stage 1 is
unchanged. A force-retiring destroy mutation would now fail (callback
fires during destroy); removing `tls_in_pool` from `cancel` still turns
reentry `.Busy` → `.Input` and fails. The finding-3 pin in
[test_stages.py](test_stages.py) asserts the stage-2 segment explicitly;
no Python test method was added, so the exact counts in `check.py`
(`Ran 89 tests` pass dir, `Ran 24 tests` lifetime) are unchanged.
Statically re-verified counts: 89 pass-dir `test_` methods, 24 lifetime,
24 region controls, 47 `decisions` `@(test)`, 1 `gpu`, 32 `pixel_buffer`
— all matching the exact `check.py`/`region_evidence` patterns. Deps
closures for the two §7 packages (`scoped_clip_vector`,
`scoped_pool_consumer`, decisions-only, libSystem-only `replay` otool
kind) and the three native-control mutation anchors (each exactly once)
were re-traced with no stale expectation found.

Per this worker's instructions no executable tests were run here
(reads/edits only). Still required from the unsandboxed verify command:
a fresh integrated `check.py` run in a new empty
`GEKKO_PASS_EVIDENCE` under `.raven` (seams-on private cases in debug
and speed, deps, native readback incl. corrected mode-5 stages 1–2,
controls, mutations, benchmark, parent region regression), plus the
coordinator `rmdir` of the two empty pre-fix orphans
`run.lzw9kouq`/`run.l0et4_0e` recorded in implementation.md §§9–10.
Neither the `6ZiahWXv` nor the earlier `9asmx87e` evidence may be reused
for approval. Details: [implementation.md §10](implementation.md).

## Latest visit: stale native total 521 corrected to 523 (static audit)

Latest diagnostics inspected, not reused for approval:
[.raven/pixel-pass-check.log](../../.raven/pixel-pass-check.log) and
`.raven/pixel-pass.ebnazh09/` (`incomplete.log` present, no manifest).
That run passed provenance, lean, vectors, quint, every witness/random
stage, replay, python (`Ran 89` + `Ran 24`, OK), debug and speed — both
seams-on private runs emitted all ten `PASS_CASE` records — and deps,
then failed only `native`: the readback binary printed the matrix line
and panicked at the final counter require in
[readback/main.odin](readback/main.odin) (`main.odin:401`).

Re-derivation: `encoder_begins` is bumped in `pass_open`
([scoped_pass.odin](../scoped_pass.odin)) only after `begin_overlay`
succeeds, so a scope counts only if it passes device/phase/target
preflight. Totals: 256 matrix scoped begins + 256 legacy background
draws (one per matrix scene) + 9 `run()` modes + 2 mode-6 alias scopes
= **523** begins and ends, and `run()` executes 11 scopes. The two alias
scopes are the only §7 additions passing preflight (a `.RenderTarget`
IOSurface texture aliasing the Direct ticket); every other mode-6
rejection (foreign renderer `.Device`, kinds 0–4/view/buffer-backed/
mismatched-pixels `.Target`, completed command `.Phase`) returns before
`begin_overlay`. The deps-audit section above stating
"`importer=521`, 9 scopes" is superseded by this derivation and by
[implementation.md §11](implementation.md).

Fix already in tree, audited this visit (fixture/auditor totals only, no
assertion weakened, `gt` counts unchanged at 265/256/261):
[readback/main.odin](readback/main.odin) requires and prints
`importer=523` and `11 scopes`; [native_controls.py](native_controls.py)
and [test_native_controls.py](test_native_controls.py) pin the same two
lines. Cross-consistency is now also pinned statically in
[test_stages.py](test_stages.py)
(`test_review_findings_exit_damage_pool_reentry_and_inventories`): the
fixture require/print lines, both auditor lines, the auditor fixture
lines, the absence of `importer=521` in fixture and auditor, and
`begin_overlay` preceding the `encoder_begins` bump in `pass_open`. No
Python test method was added, so the exact counts (`Ran 89` pass dir,
`Ran 24` lifetime) are unchanged.

Stages after `native` (never reached in `ebnazh09`) were traced against
their producers with no stale expectation found: the three
`native_controls.py` mutation anchors (overlap in `matrix.odin`,
restore in `scoped_pass.odin`, order in `matrix.odin`) occur exactly
once each (counted statically); the `verify.py --mutations-only` anchors
(parent-window and source-origin in `decisions/pass.odin`,
visible-retry in `decisions/decisions.odin`, end-obligation in
`decisions/pass_capability.odin`) likewise occur exactly once each with
the exact `s.end_owed = false\n\treturn true` anchor; benchmark
`run.sh`/`report.py` requirements match `check.py`'s
`audit_benchmark` file inventory; and the parent-region mapping and
`Ran 24` controls pattern in `run_parent` still match
[region/check.py](../region/check.py). All ten required stage runners
already exist in [check.py](check.py); no runner was missing.

Per this worker's instructions no executable tests were run here
(reads/edits only). Still required from the unsandboxed verify command:
a fresh integrated `check.py` run in a new empty `GEKKO_PASS_EVIDENCE`
under `.raven` (native debug+speed readback with the 523 total,
pristine/mutant/restored controls, mutations, benchmark paired timing,
parent region regression), plus the coordinator `rmdir` of the two
empty pre-fix orphans `run.lzw9kouq`/`run.l0et4_0e` under
`$(python3 -B scripts/odin_paths.py)` (still present, empty; this
sandbox cannot remove them). The `ebnazh09` evidence must not be reused
for approval. Details: [implementation.md §11](implementation.md).
