# Layout independent test record

## Status (read first)

**Verified baseline (latest executed gate).** `.raven/layout._tmmbhgz` (`.raven/layout-check.log`),
`RESULT PASS`: 84/84 commands as expected; 38/38 package tests in `-o:none` and `-o:speed`
(`-vet`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, zero memory errors); 28,083/28,083 Lean oracle rows
equal to public `update`; independent comparisons generic 3,000, Emaki 7,522 and Bukko 2,940
(both read `Result.snapped`); Emaki raw-vs-quantized divergence report of 144 cases including
`1e-6 x 720`; scene consumer `SCENE ok=1 frames=36 points=104988 rects=488 clips=488
failed_resizes=3 extra_frames=4 touching=4 disjoint=2 flex3=2 mismatches=0`; directed and random
ITF replay (372 states) in both modes with 11 rejected malformed variants; 11 source mutation
controls plus `itf-count`; benchmark with 24 `BENCH` and 24 `BUILD` rows (12-node Bukko) and the
measured `ALLOC success_calls=0 failure_calls=0 control_calls=1`
(numbers in `implementation.md`).

**Since that run (not executed here; shell refused `lean`, `odin`, `python3`):** only
`layout/Layout.lean` (new water-filling and `growLine` theorems, `levelOf`/`growLine` re-expressed
with identical values) and `layout/check.py` (`REQUIRED_THEOREMS`, manifest `source_hashes` and
`reference_hashes`) changed. No test, oracle, model, replay or Odin source changed, so the
independent tests are preserved. Run `python3 -B layout/check.py`; the first failure, most likely
at `lean-prove`, is the work list. The older paragraphs below are historical.

**Two states, kept separate.** (Retry notes lower in this file that say a stage "never ran" are
historical; every such stage passed in the executed gate below.)

1. *Last executed gate* (evidence `.raven/layout.hq3a2lxq`, `RESULT PASS`, 82/82 commands as
   expected): 37/37 package tests in `-o:none` and `-o:speed` with
   `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`; 28,083/28,083 Lean oracle rows equal to public `update`;
   directed (20 states) and random (12 traces, 372 states) ITF replay in both modes; all 11
   negative ITF variants rejected; 10 source mutation controls plus the ITF count control failing
   on their witnesses. That run was then reviewed and rejected with six blockers.
2. *This pass* (retry after the review) edited sources to repair those blockers. **Nothing edited
   in this pass has been compiled, proved or executed**: `odin`, `mise`, `lean`, `quint`, and
   `python3 -B layout/check.py` were refused for approval in this shell. The coordinator must run
   `python3 -B layout/check.py` and treat its first failure as the work list. The latest executed
   attempt (`.raven/layout.x_jsflxl`) stopped at `unit-none`: `logical_end_and_snapped_span_diagnostics`
   gave the root an explicit width (`Invalid_Root`); the test now uses an explicit-width row box
   under the root and expects `Logical_End` at index 3. Changes since the passing run: Lean proofs
   of the water-filling, cursor and containment obligations (`layout/Layout.lean`, newly written
   and never elaborated; `REQUIRED_THEOREMS` in `check.py` lists them), Emaki/Bukko snapped boxes read from `layout.Result.snapped` (no second
   snapping helper in `scene/compare.odin`), off-grid Emaki threshold widths and a full-field
   raw-vs-quantized divergence report, builder-reuse benchmark rows and measured allocation
   counters, touching, disjoint and three-flexible-children scene cases, two new unit tests
   (`logical_end_and_snapped_span_diagnostics`) and a published-box corruption control.

**Test-step pass (latest, unexecuted).** The shell refused `python3 -B layout/check.py` and
`.raven/raven lean prove` for approval, so no command ran. The latest executed attempt
(`.raven/layout.g2icywqc`, `.raven/layout-check.log`) failed at `lean-prove` on ten deprecated
`if_pos`/`if_neg` sites in `layout/Layout.lean`. The file on disk (21:54) now uses
`ite_eq_left`/`ite_eq_right` at those sites (lines 169, 171, 191, 194, 326, 332, 353, 356), which
are the replacements the toolchain suggested; this is unverified. If `lean-prove` rejects them,
fall back to `ite_cond_eq_true`/`ite_cond_eq_false`. Every gate after `lean-prove` has not run on
this revision. Production code and invariants were not changed or weakened in this pass.

Latest test-step attempt: `python3 -B layout/check.py` was again refused for approval, so nothing
ran. `.raven/layout-check.log` (22:04, `._tmmbhgz`, PASS) predates the newest `layout/Layout.lean`
and `layout/check.py` edits (22:24); `layout/layout.odin` (20:04) and all tests, oracle, model and
replay sources are older than that PASS and unchanged since.

No file outside `layout/` was changed. Applications, `ui/` and other packages are untouched.

**Latest test-step pass (unexecuted).** `python3 -B layout/check.py` was refused for approval
(plain and with output redirected), so nothing ran and no result is claimed. The log on disk
(`.raven/layout-check.log`, evidence `.raven/layout.jg7opwuf`, 22:26) failed at `lean-prove` with
`by_contra` unknown tactic and `Int.ediv_add_emod` unknown constant. `layout/Layout.lean` was
edited after that log (22:27): a `by_contra` macro at line 696 and `Int.emod_def` in `div_step`
(line 1224). By reading, `Int.emod_def`, `Int.emod_nonneg` and `Int.emod_lt_of_pos` match their core
signatures, but the file has not been elaborated. `layout/layout.odin` (20:04), the tests, oracle,
models and replay are unchanged since the last PASS (`._tmmbhgz`), and no invariant was weakened.
The next run's first `RESULT FAIL` line is the work list; later gates are unexecuted for this
revision.

## Commands (repository root, foreground, in this order)

```
python3 -B layout/check.py
```

Keep the exit status and the `evidence:` path it prints. Evidence is in
`.raven/layout.<id>/` (logs, binaries, manifest, Lean oracle, actual rows, ITF traces, mutation
copies, `manifest.json`); the aggregate log is `.raven/layout-check.log`. When the gate fails,
run one layer by hand:

```
# unit and independent tests, both optimization modes (counters on)
ODIN_TEST_FAIL_ON_BAD_MEMORY=true odin test layout -vet -o:none  -out:.raven/layout-t-none  \
  -define:LAYOUT_COUNTERS=true -define:ODIN_TEST_TRACK_MEMORY=true \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
ODIN_TEST_FAIL_ON_BAD_MEMORY=true odin test layout -vet -o:speed -out:.raven/layout-t-speed \
  -define:LAYOUT_COUNTERS=true -define:ODIN_TEST_TRACK_MEMORY=true \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
# one test: add -define:ODIN_TEST_NAMES=layout.ind_hits_partition_and_match_paint
# external consumer: scene on a real ui.Window, then the independent comparison
odin build layout/scene -vet -o:none -out:.raven/layout-scene && .raven/layout-scene
.raven/layout-scene compare <cases.jsonl>
```

`lean_oracle_vectors` needs `LAYOUT_CASES`, `LAYOUT_ORACLE` and `LAYOUT_ACTUALS`, which only
`check.py` produces. Running it by hand without them fails by design; select the other tests with
`ODIN_TEST_NAMES`, or run the whole gate.

## What this pass added

| Where | Addition |
| --- | --- |
| `layout/independent_test.odin` (new) | eight tests, expectations written from arithmetic in that file |
| `layout/check.py` | reviewed import set for the new file; required-name check; three mutation controls; exact ITF diagnostics |
| `layout/tests.md` | this record |

### New tests

Each expected value comes from the stated input, never from a production helper: whole-point
sums, a greedy packer written in the test, `floor((k*t + 128) / 256)` with its own floor division,
and exact proportional shares `inner * w / W`. Only input builders (`env_make`, `run`, `leaf_node`,
`line_shares`) are shared with `layout_test.odin`.

| Test | Independent oracle | Covers |
| --- | --- | --- |
| `ind_emaki_geometry_exact` | in-test packer, row and toolbar heights, per-control `x`/line, snapping at 1x and 2x | wrapping row of 16 fixed controls above a growing canvas; widths 1100, 1098 (exact one line), 1098 minus one tick (wraps one control), 360, 97 and 20 (one control per line); short heights (canvas 0, never shrinks); literal anchors at 360x240 (rows 5/4/4/3, toolbar 184, canvas 56 at y 184) |
| `ind_toolbar_growing_entry` | `max(0, W - 184)` entry width, running `x`, centered `top` | toolbar with a growing entry and fixed controls at 600, 184 (exact fit), 183.996 (one tick short), 100 (overflows toward +x, no shrink), 1000.5; 1x and 2x |
| `ind_header_body_footer` | `body = max(0, H - 70)`, footer after body | vertical body with reserved 40 header and 30 footer at 300, 70, one tick under 70, 50, 0 and 1000.5 |
| `ind_wrapped_line_alignment` | per-line heights 5 and 2 | Start, Center, End and Stretch inside wrapped lines (a line, not the container, is the cross span) |
| `ind_growth_shares_exact_and_proportional` | exact rational shares | sums equal the spend and each share is strictly within one tick of `inner*w/W` for 5 weight sets x 6 spans; three hand-solved capped water levels (60 -> 5,48,7; 20 -> 4,9,7; 200 -> all at cap) |
| `ind_hits_partition_and_match_paint` | half-open pixel-center counting on the published snapped rects | every pixel center in the parent belongs to exactly one of three equal children, none outside; adjacent edges shared; empty snapped boxes at 3.7+1 (1x); fractional and negative origins; 1x and 2x |
| `ind_resize_round_trip_and_failed_resize` | first publication kept by value | wide -> narrow -> short -> tiny -> wide reproduces the first publication; four rejected viewports change neither `used` nor any backing byte; the next resize recovers |
| `ind_wrap_axis_and_primary` | diagnostic fields | wrap on a column is `Incompatible_Option` (field Wrap, axis Y, node 0) for primary X and legal for primary Y; a rejected first update publishes nothing |

### New gate entries in `layout/check.py`

- `IMPORTS` has `layout/independent_test.odin: {core:testing}`. The file uses nothing else, so
  `-vet` has no unused import to reject.
- `REQUIRED_INDEPENDENT_TESTS`: the gate fails if any of the eight tests is renamed or deleted.
  The test count is still read from the sources (`@(test)` lines), so the new tests are counted
  and a test that does not run fails `check_test_log`.
- Three mutation controls on private copies, each with the existing baseline-first rule (the
  unchanged copy must pass the same single selected test first, the mutant must compile and fail
  that test with the named text):

| Control | Edit | Test | Diagnostic |
| --- | --- | --- | --- |
| `stretch-ignores-line` | `avail = line_h` -> `avail = inner` | `ind_wrapped_line_alignment` | `wrapped-line alignment` |
| `share-rounding` | prefix-difference shares -> `residual * weight / rest_weight` | `ind_growth_shares_exact_and_proportional` | `growth sum` |
| `independent-span-rounding` | `s1 := snap_edge(pos + size)` -> `s0 + snap_edge(size)` | `ind_hits_partition_and_match_paint` | `partition frame` |

  Each anchor occurs exactly once in `layout/layout.odin` (checked with `grep -c`, result 1 each).
  The mutants keep every local used, so `-vet` cannot turn them into compile failures (the second
  keeps `after`, which `before = after` still reads).
- ITF negatives and the corrupted-count control now require the driver's own text
  `field <name>: expected <value>` (printed by `vendor/raven/quint-odin/driver.odin:292`). The old
  control only searched for the letter `n`, which almost any message contains, so it could not
  fail. The `wrong-err`, `wrong-count` and `wrong-pub-length` variants use the same form.

## Review of the existing implementation (reading only)

I read `layout.odin` end to end, `layout_test.odin`, `oracle_test.odin`, `support_test.odin`,
`scene/main.odin`, `scene/clients.odin`, `check.py`, and the `ui` entry points the scene uses.

- **Production.** No defect found. Checked by hand: tick rounding (floor, then ties toward +inf),
  `snap_edge` floor division, inclusive fit and strict break, line maxima for the secondary
  axis (heads store `agg`, reverse index order makes children final before parents), forward
  placement (parents precede children), 64-bit headroom in `level_fits` and `distribute`
  (largest products about 2^57), the 49-probe bound (`hi = 2^16 * spend`, `spend <= 2^33`), and
  why one distinct breakpoint can lie in a grid cell (two ratios with denominators <= 255 differ
  by at least 1/65025 > 2^-16). Failure leaves the publication untouched because `used` is written
  last and candidates live in `Work.cand`.
- **Existing tests.** Spot-recomputed `inclusive_exact_fit_and_strict_break`,
  `wrapping_lines_and_oversized_first` (measured 50 x 14), `water_filling_witnesses`
  (`14 -> [4,10]` comes from prefix rounding, not a bug), `precision_and_numeric_range`
  (snapped start -16777218, end 16777222) and `oversized_unused_cross_axis_sum_with_negative_origin`.
  All agree with the code.
- **ui API.** Every `ui` call in `scene/main.odin` exists with the used signature
  (`begin_frame`, `push_clip`, `add_target`, `pop_clip`, `commit_frame`, `abort_frame`,
  `window_commands`, `window_pick`, `raster_bounds`, `window_init`, `window_close`). The scene's
  independent clip rule (inverted is empty, touching stays) matches `ui.clip_intersect`.
- **Cosmetic.** `sample_point` and `probe_rect` in `scene/main.odin` have an extra tab of
  indentation. It compiles; `odinfmt` would change it.

## Risks I could not rule out without running

1. A compile error or `-vet` finding in any hand-written file. The new file avoids nested
   procedures that reuse outer names (the `-vet` shadowing check), uses only `core:testing`, and
   types its running offsets as `i64`. Still unverified.
2. Implicit `{...}` literals for slice parameters in the older tests (`line_shares(&e, {0, 0}, ...)`)
   are accepted by Odin as far as I know. The new tests use typed `[]i64{...}` literals.
3. The "omit-ancestor-clip" scene control expects the word `mismatch`; the scene prints
   `MISMATCH ...` (uppercase) and `mismatches=N`. The `SCENE ... mismatches=` line contains
   `mismatch` as a substring, so the needle should match, but it depends on the final line being
   in the captured log.
4. Lean (`Layout.lean`, `LayoutDriver.lean`), the Quint models, `oracle.py` and the benchmark were
   not read line by line in this pass. They are the likeliest sources of the first real failures.
5. Quint is pinned to 0.35.0 in `mise.toml`; `check.py` requires `0.35*`. `quint run --backend rust`
   is copied from the atlas gate, which has already passed that step.

## Evidence the gate already requires (unchanged)

Lean proof with axiom audit, executable Lean oracle compared with `oracle.py` and with the Odin
rows, both package builds with dependency closures, reverse-edge check that `ui` does not reach
`layout`, private-name negatives, `-vet` tests in `-o:none` and `-o:speed` with
`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, the external consumer (3000 generic trees, Emaki and Bukko
threshold cases against `oracle.py`, the live `ui.Window` run across resizes), Quint directed and
random ITF replay with negative variants, the benchmark with a counting allocator, and baseline-first
mutations.

## Retry 5 test-step update

- **Run status.** `python3 -B layout/check.py` could not be run in this step either: the shell
  refused approval. Nothing below was executed. The last real run was
  `.raven/layout.n4mtw1d6` (`unit-none`: 36 of 37 passed; `lean_oracle_vectors` failed).
- **Root cause of that failure** was a test-side formatting bug, not production layout: a literal
  `{` in an `fmt.sbprintf` format string is parsed by Odin's `fmt` as a `{}` placeholder and printed
  `%!(MISSING CLOSE BRACE)`. `oracle_test.odin` was fixed by the implementer.
- **Same bug found by this step.** `scene/compare.odin` had the identical pattern on the row prefix
  (`"{\"id\":%d,..."`). Every `compare` row would have been corrupted and the scene stage would
  have failed after the unit stages. The prefix is now written with `strings.write_string`; only
  the `%d`/`%s` tail uses `sbprintf`. A grep over `layout/**/*.odin` finds no other formatted
  string containing a literal `{`.
- **Reproduce:** `python3 -B layout/check.py` from the repo root; read the printed `evidence:`
  path and `.raven/layout-check.log`. The first `RESULT FAIL` line is the next work item.
- **Still unchecked:** `unit-none` and `unit-speed` rerun, the oracle comparison, Quint replays,
  scene consumer, benchmark and mutation controls. Production (`layout.odin`) was not changed.

## Pass update (Retry 6 review)

No command could run in this pass: `python3 -B layout/check.py`, `.raven/raven quint check` and a
plain shell probe were each refused for approval. Nothing was executed and no result is claimed.

The latest logged run (`.raven/layout-check.log`, evidence `.raven/layout.zfodiwas`) passed every
stage through `scene-run-speed` and failed at `quint-check-directed` (QNT099 cyclic declarations on
`rowsOf`, its local `val ls`, `failCode` and `m_update`). `layout/model.qnt` was then edited so that
`rowsOf` is `rowsWith(c, lines(c))` and `m_update` calls `failCode(c)` inline. By reading, no
definition in the model refers to itself or to a later one, so the edit should clear the parse
error. That is unverified. `quint-check-directed` and `-random`, the ITF replays, the negative
Quint probes, the benchmark and the mutation controls have never run. No production or test source
was changed in this pass.

Reproduce: `python3 -B layout/check.py` from the repo root, in the foreground. Keep the exit status
and the printed `evidence:` path. The first `RESULT FAIL` line in `.raven/layout-check.log` is the
next work item.

## Pass update (replay-build fix review)

**Nothing was executed.** `python3 -B layout/check.py` was refused for approval again (two attempts,
plus one with output redirected to `.raven/layout-check.log`, which was not rewritten). No result is
claimed. No production, test or gate file was changed in this pass; only this section was added.

Last logged run (`.raven/layout-check.log`, evidence `.raven/layout._2ymwtp8`) passed the Lean
stages, `unit-none`/`unit-speed`, the scene comparisons (generic, Emaki, Bukko), `quint check`,
`quint run` and `quint simulate`. It failed at `replay-build-none` because `layout/replay/main.odin`
called the nonexistent `q.type_err`. Line 156 now uses
`q.in_field(q.Decode_Fault{.Type_Mismatch, "unknown operation", 0}, "op")`.

Checked by reading against `vendor/raven/quint-odin` (not compiled):
- `Decode_Fault{kind, detail, offset}` and `Decode_Error :: Maybe(Decode_Fault)` (`json_strict.odin`);
  `in_field(e: Decode_Error, name)` accepts a bare fault by implicit conversion (`itf.odin:524`).
- Every other `q.*` symbol used by the runner exists with a matching signature: `alloc_slice`,
  `check_field`, `check_list` (needs comparable elements; `Row` and `Cfg` are all `i64`), `expect_int`,
  `expect_list`, `expect_record`, `expect_string`, `in_index`, `require_exact_fields`,
  `require_field`, `Driver` (field names and signatures match), `run_cli`, `Field_Diff`, `Record`, `Value`.
- Every `layout.*` symbol used exists: `Node`, `Request`, `Viewport` (positional
  `left, top, width, height`), `Kind.Leaf/Row`, `Axis.X`, `Result`, `Work`, `Publication`,
  `publication_make`, `view`, `update`, and `Diagnostic.code`.
- No local shadows a package-level name, so `-vet` shadowing should not trigger.

Remaining unrun stages: `replay-build-none`, the directed and random ITF replays, the negative Quint
variants, the benchmark and the baseline-first mutation controls.

Reproduce (repository root, foreground):

```
python3 -B layout/check.py > .raven/layout-check.log 2>&1; echo $?
```

Keep the exit status and the printed `evidence:` path. The first `RESULT FAIL` line in
`.raven/layout-check.log` is the next work item.

## Pass update (bench fix review)

**Nothing was executed.** `python3 -B layout/check.py` was refused for approval (three attempts,
including one redirecting to `.raven/layout-check.log`, which was not rewritten). No result is claimed.
No production, test or gate file was changed in this pass; only this section was added.

Last logged run ended `RESULT FAIL: bench`. Cause: the `wrap-y-N` workloads used a wrapping Row with
`primary = .Y`, which the validator rejects (`Incompatible_Option`, field `Wrap`, axis `X`). The
validator is correct. `layout/bench/main.odin` now builds `wrapping_y` as a wrapping Column
(`layout/bench/main.odin:74`) with swapped leaf extents, matching `primary = .Y` (line 238). By reading,
this is consistent with the diagnostic. The same log showed `ALLOC success_calls=0 failure_calls=0`.
Every stage before bench passed in that log. The mutation stage has never run.

Reproduce (repository root, foreground):

    python3 -B layout/check.py > .raven/layout-check.log 2>&1

Keep the exit status and the printed `evidence:` path. The first `RESULT FAIL` line in the log is the
next work item.

## Pass update (Retry 9 mutation-control review)

**Nothing was executed.** `python3 -B layout/check.py` was refused for approval (three attempts, one with
redirection). No result is claimed. No production, test or gate file was changed in this pass.

Last logged run (`.raven/layout-check.log`, evidence `.raven/layout.i5hv5f0m`, 12:13) passed every stage
before the mutation controls and the first three controls (`fit-equality-breaks`, `snap-offset`,
`quantize-tie`: baseline passes, mutant fails on the named test). It failed at
`control-failed-update-corrupts-mutant` (exit 0, expected failure): the old edit hit the
`Output_Capacity` branch, which `failed_updates_preserve_publication` never reaches.

Read-only check of the Retry 9 fix: `check.py:809-810` anchors on
`if d := validate_request(req, work, pub); d.code != .None {\n\t\treturn d` (present in `layout.odin`,
`update()`, near line 436) and inserts `pub.used = 0` before the return. The test's cases 0, 1 and 3
(invalid geometry, bad scale, empty tree) fail there and then assert `e.pub.used == used` (3), so the
mutant should fail the named test and the diagnostic needle `failed_updates_preserve` appears in the
runner's failed-test summary. The mutant compiles under `-vet` (no unused locals). Unverified by run.

Not yet run: this control after the fix, and every later control (`stretch-ignores-line`,
`share-rounding`, `independent-span-rounding`, scene and ITF controls).

Reproduce (repository root, foreground): `python3 -B layout/check.py > .raven/layout-check.log 2>&1`.
Keep the exit status and the `evidence:` path; the first `RESULT FAIL` line is the next work item.

## Retry note: static check of the two guesses (not executed)

`python3 -B layout/check.py` was again refused for approval, so no gate ran in this pass.
Read-only checks done instead:

- `vendor/raven/cli/quint.odin:141` prints `ITF directory <dir> (seed <seed>)` before running, so
  the regex in `check.py` (`quint-simulate-directed`, seed 42) matches the directed simulate too.
- `scene/main.odin` `check_flex3`: 10 points split in three gives exact edges 3.33 and 6.67. Pixel
  rounding at 1x gives 3 and 7. At 2x, edges of 6.67 and 13.33 device pixels round to 7 and 13, which
  is 3.5 and 6.5 points. These match the expected values.
- Not confirmed by reading: that a `.Stretch` root Row gives each leaf height 4. The scene reports
  it through `report(...)` if it is wrong.

Remaining for the coordinator: run `python3 -B layout/check.py`, keep the `evidence:` path and the
exit status, and treat the first failure in `.raven/layout-check.log` as the work list. The last
log on disk (`.raven/layout.hq3a2lxq`) predates the edits in the status section above.

### Standalone builds and source provenance

The standalone gate exercises both client geometries against the independent
oracle in this repository. It records the upstream digests in `reference_pins`.
Only files actually read and verified are listed in `reference_hashes`.
When `.raven/layout-reference` exists, both original files must match their
pinned revisions before and after the run. The Riela layout workflow sets
`GEKKO_REQUIRE_LAYOUT_REFERENCES=1` to require the prepared originals even
if the entire directory is missing. Neither mode changes the test corpus.
