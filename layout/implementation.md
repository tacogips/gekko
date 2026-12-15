# Layout implementation record

Implements the approved `layout/design.md` (review: `layout/design-review.md`). This is a
headless, general-purpose row/column layout package. It is **not** CSS and makes no CSS parity claim.

## Verification status (read first)

**Verified baseline.** `.raven/layout._tmmbhgz` (`.raven/layout-check.log`), `RESULT PASS`:
84/84 commands exited as expected; Odin `dev-2026-12-nightly:709b1cf`, Quint 0.35.0, Lean 4.36.0;
`.raven/raven lean prove` 235 declarations / 165 theorems with only `propext`, `Classical.choice`
and `Quot.sound`; 28,083/28,083 Lean oracle rows equal to public `update`; 38/38 package tests in
`-o:none` and `-o:speed` under `-vet` with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`; generic (3,000
trees), Emaki (7,522) and Bukko (2,940) comparisons against `oracle.py` in both modes; the scene
consumer (`SCENE ok=1 frames=36 points=104988 rects=488 clips=488 failed_resizes=3 extra_frames=4
touching=4 disjoint=2 flex3=2 mismatches=0`); directed (20 states) and random (12 traces, 372
states) ITF replay in both modes plus 11 rejected malformed ITF variants; 11 source mutation
controls and the ITF count control, each after its passing unmodified baseline; 24 `BENCH` and 24
`BUILD` rows and the measured `ALLOC success_calls=0 failure_calls=0 control_calls=1`.
That run was reviewed (`layout/review.md`): findings 2 to 6 of the first review and the five
non-blocking items are resolved; two blockers remained (below).

**This pass (not executed).** The shell refused `odin`, `mise`, `lean`, `quint`, `.raven/raven`
and `python3` here, so the following edits were written but **never elaborated or run**:

1. `layout/Layout.lean` closes the Lean blocker of the review (finding 1):
   `levelOf` is now `levelAt cw t (search ...)` with `inCell` and `pick` helpers (same values; a
   structural split so the proofs need no `let`/`match` surgery) and `growLine` is expressed with
   `capsOf`, `capSum`, `reserveOf`, `spendOf` (same values). New theorems, in the order proved:
   `terms_sum_split`, `terms_sum_lower`, `restW_zero_total`, `level_arith`, `level_core`,
   `level_exact`, `levelAt_ok`, `levelOf_ok` (exact saturated-set selection with ties,
   `satCap <= t`, `0 < restW`), `level_equation` (`(terms R W).sum = W * t`), `shares_total_ok`
   (the old `shares_total` with its `hW` hypothesis discharged), `div_step`, `assign_capped`,
   `shares_capped` (`0 <= share <= cap`), `growLine_length`, `growLine_total`,
   `growLine_no_deficit`, `growLine_reservation`, `growLine_shortage`, `growLine_slack`,
   `growLine_capped`, and the direct `clampT_ge_min`/`clampT_le_max`.
   Hypotheses are explicit: capacities and weights nonnegative, weights at most 255,
   `0 < t < total capacity`, `t < 2^32`; for `growLine` also `0 <= reservation` and
   `inner < 2^32`. They are the ranges the Odin validation enforces (design.md numerical limits).
   The block is wrapped in two `section`s that turn the unused-variable linter off because most
   hypotheses are consumed by `omega`; the proofs use `ite_eq_left`/`ite_eq_right` (the old
   `if_pos`/`if_neg` are deprecated errors in this toolchain, as the attempt-11 log showed) and the
   `grind` tactic only as the first alternative of the `mulac` ring macro.
2. `layout/check.py`: `REQUIRED_THEOREMS` lists the new theorems (a deleted one fails the gate);
   `manifest.json` notes now carry `source_hashes` (every `.odin/.lean/.qnt/.py/.md` under
   `layout/`) and `reference_hashes` (the two frozen `.raven/layout-reference` files).
3. This file and `tests.md`: baseline status and the bench numbers of the verified run.

Run `python3 -B layout/check.py > .raven/layout-check.log 2>&1` and treat the first failure as the
work list; `lean-prove` is the first gate that elaborates the new proofs, so tactic or lemma-name
failures (candidates: `Int.ediv_add_emod`, `Int.emod_nonneg`, `Int.emod_lt_of_pos`,
`List.find?_eq_none`, `List.find?_some`, `List.mem_of_find?_eq_some`, the `grind` macro branch)
would surface there. Nothing in the Odin, Python oracle or Quint sources changed in this pass.

**Repair pass after verify attempt 14 (`.raven/layout.jg7opwuf`, `lean-prove` failed; not re-run
here, the shell refused `.raven/raven`).** Lean reported only these defects, all fixed in
`layout/Layout.lean`:
- `by_contra` is not a tactic in core Lean (seven "unknown tactic" parse errors, which also truncated
  `mul_lt_cancel`, `mul_le_cancel`, `isSat_false_lt`, `level_arith`, `level_exact`, `div_step`).
  A `by_contra h` macro (`refine Classical.byContradiction fun h => ?_`) is defined before first use.
- `Int.ediv_add_emod` is unknown: `div_step` now uses `Int.emod_def` (`a % b = a - b * (a / b)`).
The remaining unsolved-goal reports were consequences of those parse errors. The proofs were
re-read by hand against the reported goals; the next `lean-prove` is the confirming run, and every
gate after it is still unexecuted for this revision.

### Historical status notes (earlier passes, superseded by the baseline above)

Two states, kept separate:

- **Last executed gate:** `.raven/layout.hq3a2lxq`, `RESULT PASS` (82/82 commands as expected;
  `.raven/layout-check.log` at that time). The review of that run (`layout/review.md`) rejected it
  with six blockers.
- **Latest executed attempt:** `.raven/layout.x_jsflxl` (verify attempt 10). Gates through
  `negative-distribute` passed (Lean proof of the previous `Layout.lean`, olean, driver, both package
  builds, closures, reverse-ui, negatives) and `unit-none` failed on one test:
  `logical_end_and_snapped_span_diagnostics` put an explicit width on the root, which the design
  forbids (`Invalid_Root`). Fixed in this pass: an explicit-width row box under the root now holds
  the 16,000,000 + 1,000,000 point children and the diagnostic is expected on index 3.
- **Latest executed attempt after that:** `.raven/layout.g2icywqc` (verify attempt 11) failed at
  `lean-prove` with ten error-level `if_pos`/`if_neg` deprecation diagnostics (Layout.lean lines
  169, 171, 191, 194, 326, 332, 353, 356) and nothing else was reported by Lean. The call sites
  were rewritten to the toolchain's suggested `ite_eq_left`/`ite_eq_right` names (the file on disk
  already carries that edit). Whether those lemmas have the argument shape the `rw` calls assume is
  **unconfirmed**; if `lean-prove` rejects them, use `ite_cond_eq_true _ _ (eq_true h)` and
  `ite_cond_eq_false _ _ (eq_false h)`, which rewrite identically to the old `if_pos`/`if_neg`.
  Every gate after `lean-prove` is still unexecuted for this revision.
- **This pass: not executed.** The shell refused `odin`, `mise`, `lean`, `quint` and `python3`
  here, so everything below is written but has **not been compiled, proved or run**. The Lean
  proofs added in this pass (see the table) were never elaborated: tactic, lemma-name or
  `-vet`/warning failures are possible, and `lean-prove` is the first gate that will exercise them.
  Run, from the repository root:

      python3 -B layout/check.py

  and treat its first failure as the work list. `.raven/layout-check.log` holds the aggregate log of
  the most recent run and `.raven/layout.<id>/` the evidence.

Unchecked commands: `odin build|test` (every package), `.raven/raven lean prove|olean`,
`lean --run`, `.raven/raven quint check|simulate`, `deps.py`, `otool`, the benchmark and
`layout/check.py` itself.

### Repairs in this pass (review findings 1 to 6)

1. Lean (`layout/Layout.lean`, written in this pass; the earlier claim that it was already done was
   wrong, the file had not changed): inner span, cursor/containment and the water-filling
   theorems on the real `terms`, `fits`, `search`, `assign` and `shares` definitions (table
   below). `terms` and the sums `satCap`/`restW` were re-expressed as structural recursions with
   the same values (the earlier `filterMap`/`foldl` forms were awkward to reason about), and
   `shares` now calls them. (The gaps this pass left, the `R/W` level equation, the bound
   `share <= cap` and the `growLine` clauses, were closed in the later pass described under
   "Verification status"; they are in the table below.)
2. `scene/compare.odin` no longer snaps: Emaki and Bukko `snap` columns are `layout.Result.snapped`
   converted back to device pixels. `oracle.py` derives Bukko's unclipped pixel boxes
   independently (`bk_raw_boxes`).
3. `oracle.py` adds off-grid widths straddling every wrap and visibility threshold
   (`t - 1/512`, `t - 1/1024`, ...); `check.py` compares rows, toolbar height, canvas height,
   canvas validity and every cell's visibility between the raw f64 reference and the quantized
   reference, requires divergences (including off-grid ones and the `1e-6 x 720` witness: raw
   canvas valid, quantized canvas width zero) and records the first ones in the manifest.
4. `bench/main.odin`: Bukko has its 12 nodes (with the preview), builder reuse is timed separately
   (`BUILD` rows) for every workload, and `ALLOC success_calls` is the measured counter.
5. `scene/main.odin`: touching clips, wholly disjoint clips (`ui.EMPTY_CLIP`), zero-area and stale
   targets, and three equal flexible children across 10 points (edges 3 and 7 at 1x, 3.5 and 6.5
   at 2x) through a real `ui.Window` at both scales.
6. This file and `tests.md`: status headers, correspondence table, distinguishing examples,
   measured numbers.

Non-blocking items: unit test `logical_end_and_snapped_span_diagnostics`; stale `CODE_NAMES`
removed; directed trace now produced by `.raven/raven quint simulate layout/directed.qnt safe 1 <len> 42`;
temp-dir cleanup failure now fails the gate (`Harness.finish`); new control
`failed-update-corrupts-box` rewrites one published box on a failure path.

## Theorem correspondence table

Each theorem is bound to the production procedure it models, the manifest vector family that
exercises the same decision through public `update`, and a semantic control that fails when the
production decision is changed (controls run after a passing unmodified baseline).

| Theorem(s) in `Layout.lean` | Production procedure (`layout.odin`) | Vector family (`oracle.py` kind) | Failing semantic control (`check.py`) |
| --- | --- | --- | --- |
| `clampMax_*`, `clampMin_ge_min` | `clamp_t` | `fit`, `grow` rows with min/max | `ind_growth_shares_exact_and_proportional` (via `share-rounding`) |
| `innerSpan_nonneg` | inner span in `place_axis` | `fit` rows with insets larger than the extent | `inclusive_exact_fit_and_strict_break` via `fit-equality-breaks` |
| `fit_inclusive`, `break_only_when_occupied`, `break_iff`, `no_break_without_wrap`, `lineNos_length` | wrap decision in `place_main` | `fit` | `fit-equality-breaks` |
| `placeX_adjacent`, `placeX_ordered`, `lineEnds_le`, `line_contained`, `lineExtent_nonneg` | cursor and line ends in `place_main` | `fit` (line IDs, origins, ends, overflow) | `fit-equality-breaks`, `stretch-ignores-line` |
| `earlyFits_iff`, `fits_iff` | `level_fits` | `grow` | `share-rounding` |
| `terms_nonneg`, `terms_sum_mono`, `fits_mono` | spend at a candidate level | `grow` (both sides of saturation) | `share-rounding` |
| `search_max`, `search_greatest`, `search_bracket` | 64-step grid search in `distribute` | `grow` (`[5,10]` witness, partial classes) | `share-rounding` |
| `breakpoints_separated` | breakpoint probe in `distribute` | `grow` (`partial-sat`) | `share-rounding` |
| `isSat_iff`, `isSat_tie`, `isSat_false_of_lt`, `assign_sat_cap`, `assign_fixed_zero` | saturation test, fixed children | `grow` (`partial-tie`, zero weight, zero capacity) | `share-rounding` |
| `assign_sum`, `assign_total`, `assign_total_zero`, `shares_total`, `shares_length`, `prefixShares_*` | prefix-difference shares in `distribute` | `grow` (fractional prefix, all saturated) | `share-rounding`, `ind_growth_shares_exact_and_proportional` |
| `terms_sum_split`, `terms_sum_lower`, `restW_zero_total`, `level_arith`, `level_core`, `level_exact`, `levelAt_ok`, `levelOf_ok`, `level_equation` | level choice in `distribute` (`levelOf`: grid result then breakpoint): exact saturated-set selection with ties, `satCap <= t`, `0 < restW`, `R/W` level equation | `grow` (`partial-sat`, `partial-tie`, the `[5,10]` witness) | `share-rounding` |
| `shares_total_ok`, `div_step`, `assign_capped`, `shares_capped` | prefix-difference shares: total `t`, `0 <= share <= cap` for every child | `grow` (fractional prefix, caps) | `share-rounding`, `ind_growth_shares_exact_and_proportional` |
| `growLine_length`, `growLine_total`, `growLine_no_deficit`, `growLine_reservation`, `growLine_shortage`, `growLine_slack`, `growLine_capped` | reservation, free span and spend in `distribute`'s caller (`grow_line`) | `grow` (shortage, overflow, slack, zero deficit) | `share-rounding`, `ind_growth_shares_exact_and_proportional` |
| `clampT_ge_min`, `clampT_le_max` | `clamp_t` (direct) | `fit`, `grow` rows with min/max | `ind_growth_shares_exact_and_proportional` |
| `snap_*`, `span_nonneg_*`, `adjacent_share_edge`, `equal_edges_equal`, `halfopen_*`, `snap_neg_ties_*` | `snap_edge`, `snap_all` | `snap` (signed ties at 1x and 2x) | `snap-offset`, `quantize-tie`, `independent-span-rounding` |
| `alignOff_*`, `alignCase_contained` | cross-axis alignment | `align` | `stretch-ignores-line` |

The "published results survive failed updates" property is not an arithmetic theorem; it is
evidenced by the Quint model plus ITF replay and the controls `failed-update-corrupts` and
`failed-update-corrupts-box`.

## Files

| File | Role |
| --- | --- |
| `layout.odin` | Production package `layout` (only `core:` free; no fmt/os/thread/time). |
| `layout_test.odin`, `oracle_test.odin`, `support_test.odin` | Unit, oracle-comparison, allocation, concurrency and counter tests. |
| `Layout.lean`, `LayoutDriver.lean` | Lean definitions/theorems and the executable oracle. |
| `oracle.py` | Independent reference (Fractions, recursive layout, Emaki and Bukko formulas); standard library only. |
| `model.qnt`, `directed.qnt`, `random.qnt` | Quint model, one directed script and random exploration. |
| `replay/main.odin` | Typed quint-odin `Driver` replaying ITF traces through the public API. |
| `scene/` | External consumer: Emaki and Bukko tree builders, `compare`, and a live `ui.Window` scene. |
| `bench/main.odin` | Timing and allocation evidence. |
| `check.py` | Fail-closed gate. |

## Decisions

- **Ticks.** 1/256 point in `i64`. Quantization is round-to-nearest, ties toward +infinity.
  Resolved preferences and logical edges are bounded by 2^32 ticks, scalar inputs by 2^24 points,
  snapped endpoints and spans by 2^24 pixels (`Numeric_Range`, `Precision_Range`).
- **Snapping.** `floor((scale*t + 128)/256)` for scale 1 or 2. Edges are snapped, then spans are
  edge differences, so adjacent boxes share an exact edge and rectangles are half-open (proved
  in Lean for the integer model).
- **Tree.** Parents precede children, root parent is -1, leaves cannot be parents, children are
  ordered by index. Wrapping is only allowed when the container's main axis equals the request's
  primary axis (`Incompatible_Option` otherwise).
- **Passes.** Measure P (reverse), place P (forward, strict-fit line breaking: a child starts a
  new line only if the line is occupied and `used + gap + base > inner`, so exact fit stays),
  measure Q from stored line maxima, place Q, snap, publish.
- **Growth.** Exact rational water-filling on a 2^16 grid: upper-mid binary search (at most 49
  probes), one breakpoint probe, saturated-set selection, then prefix-difference rounding so
  shares sum exactly to the spend. Capacity is `max - base`, or `2^32 - base` without a max.
- **Alignment.** Start, Center (`floor(slack/2)`), End, Stretch (auto-size children only);
  overflow goes to the end.
- **Failure.** Updates build into per-node candidates in caller-owned work storage and copy to the
  publication backing in index order, setting `used` last. Every failure returns a `Diagnostic`
  (code, node index, field, axis, required, available) and leaves the publication byte-identical.
  `update` makes no allocations and has no globals; independent calls on disjoint storage are
  safe concurrently.
- **Limits.** `Node_Limit` is 65535. Work and output capacity are reported before tree validation
  details, in the order fixed by the design.
- **Counters.** `-define:LAYOUT_COUNTERS=true` adds visit/probe counters used only by tests.

## Evidence design (what `check.py` demands)

1. Lean: `raven lean prove` (axiom audit, warnings fatal), published olean, executable driver over
   a manifest written by `oracle.py`; the Lean rows must equal the independent Python rows, and the
   Odin test (public `update` only) must produce byte-identical rows.
2. Independent geometry: `scene compare` runs 3000 seeded generic trees (malformed ones are in the
   Quint/unit tests), every Emaki and Bukko threshold/limit case against `oracle.py`; the raw-float
   versus quantized divergence count is recorded in the manifest.
3. `scene` on a real `ui.Window`: hits and clipped paint commands across resizes (wide, narrow,
   short, negative origin, scales 1 and 2) match independent endpoint arithmetic; failed resizes
   leave committed commands and picks intact.
4. `odin test layout -vet` in `-o:none` and `-o:speed` with
   `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, memory tracking and counters; allocation-counting and
   concurrency tests.
5. Quint: typecheck both entry modules, a directed trace (terminal `pc` equals script length, error
   codes 0/5/10/11/16/19, growth and shrinkage) and seeded random simulation, replayed through the
   public API with strict ITF decoding, plus negative ITF variants.
6. Benchmark (`-o:speed`): emaki/bukko fixtures and wide, wrapping, capped and deep trees up to
   65535 nodes; median, p95, ns/node, checksum, and a counting allocator proving zero allocation
   calls on success and failure with a control allocation that is counted.
7. Baseline-first mutations on private copies (fit boundary, snap offset, quantization tie,
   publication corruption on failure, client visibility threshold, missing clip, missing ancestor
   clip in the scene), each with an exact-one-match anchor, a passing unmodified baseline, a
   successful mutant compile and the designated failing check. A corrupted ITF count must also be
   rejected by the replay.

## Limitations

- Not CSS: no baseline alignment, percentages, min/max-content, flex-shrink, `flex-basis`
  negotiation, margins collapsing, or text-dependent intrinsic sizes (callers pass intrinsic sizes).
- Wrapping applies on the primary axis only; cross-axis wrapped lines use the per-line maximum.
- Lean proves the integer decisions (clamping, strict-fit predicate and its early exit, cursor
  placement, water-filling search/level/saturation/shares/total, snapping, alignment; see the
  correspondence table). It does **not** prove the Odin code, floating-point validation, tree
  traversal or memory safety; the Odin code is tied to the proofs only by executable vectors.
  The allocation-free property is evidenced by a counting allocator and by the package importing
  no allocating `core:` packages, not proved.
- The Quint model abstracts layout geometry to a pure expected function over a 16-entry
  configuration table; it checks publication, failure and recovery semantics, not arithmetic.
- Timing numbers are measurements on one machine; no universal latency claim is made.
- No coordinator-owned consumer port (apps, `ui/`, other packages) was changed.

## Historical retry notes (superseded)

The retry notes from here to "Distinguishing examples" are a log of earlier failed runs. Their
"not verified" remarks are historical: every stage they mention passed in `.raven/layout.hq3a2lxq`.

## Retry 3: lean-driver type error

`.raven/layout-check.log` (evidence `.raven/layout.bcrej515`) passed the version probes,
`lean prove` and `lean olean`, then failed `lean-driver` at `layout/LayoutDriver.lean:48`:
`lineNos` returns `List Nat` and the lambda `fun l => (l : Int)` did not elaborate against
`jarr : List Int → String`. Fix: `fun (l : Nat) => Int.ofNat l`. No other file changed.

**Not verified:** `python3 -B layout/check.py` was refused for approval in this shell, so the
fix is unchecked and every stage after `lean-driver` (oracle comparison, Odin tests in both
modes, Quint replays, scene, bench, mutations) has still never run. The next run's first failure
is the work list.

## Retry 4: closure gate rejected the package's own test files

`.raven/layout-check.log` (evidence `.raven/layout.xy_uvint`) now passes `lean prove`, `lean olean`
and `lean-driver`, and the `layout-none` object build, then fails in `check_closure`: the
`-export-dependencies` JSON of `odin build layout` lists `layout/*_test.odin` (Odin lists them
without compiling them into the object; the compile itself exited 0). The gate treated that as a
violation. Decision: the gate now constrains the *production* sources instead — for the `layout`
kind the non-test files in `layout/` must be exactly `layout/layout.odin` — while the directory
closure check (`CLOSURES`) is unchanged, so no renderer/platform/ui dependency can slip in.
Only `layout/check.py` changed.

**Not verified:** running `python3 -B layout/check.py` is refused for approval in this shell, so
this fix and every later stage (`package-vet`, test modes with ODIN_TEST_FAIL_ON_BAD_MEMORY, oracle
comparison, Quint replays, scene, bench, mutations) remain unrun. The next run's first failure is
the work list.

## Retry 5: oracle actuals corrupted by a literal brace in a format string

`.raven/layout-check.log` (evidence `.raven/layout.n4mtw1d6`) passed everything through
`package-speed`, the negative export probes, then failed `unit-none`: 36 of 37 tests passed and
`lean_oracle_vectors` reported all 28083 rows diverging. Cause: `oracle_case` in
`layout/oracle_test.odin` emitted the row prefix via `fmt.sbprintf(&b, "{\"v\":1,...")`; Odin's
`fmt` treats a bare `{` as an argument-index spec, producing `%!(MISSING CLOSE BRACE)`. The
production logic was not implicated (the diverging text is only the row prefix). Fix: the literal
prefix is written with `strings.write_string` and only the `%d`/`%s` tail goes through `sbprintf`.
No other `sbprintf` in `layout/` contains a literal `{`. Only `layout/oracle_test.odin` changed.

**Not verified:** `python3 -B layout/check.py` requires approval in this shell and was not run, so
the fix and the stages after `unit-none` (unit-speed, oracle comparison for real, Quint replays,
scene, bench, mutations) remain unrun. The next run's first failure is the work list.

## Retry 6: Quint QNT099 "cyclic declarations" in `layout/model.qnt`

`.raven/layout-check.log` (evidence `.raven/layout.zfodiwas`) passed every stage through
`scene-run-speed` (oracle comparison `COMPARE cases=2940`, scene `mismatches=0`) and failed at
`quint-check-directed`: the parser rejected `rowsOf`, its local `val ls = lines(c)`, `failCode` and
`m_update` as cyclic. There is no real recursion in the model; the local `val` bindings (`ls` in
`rowsOf`, `e` in `m_update`) are what Quint's declaration-dependency pass tripped on. Fix, in
`layout/model.qnt` only: `rowsOf` is now `rowsWith(c, lines(c))` with the line assignment passed as
a parameter, and `m_update` calls `failCode(c)` inline instead of binding `e`. Semantics are
unchanged (same expressions, same columns), so `layout/replay/main.odin` and `check.py` need no
change.

**Not verified:** running `.raven/raven quint check` and `python3 -B layout/check.py` is refused
for approval in this shell. The next run's first failure is the work list; stages still unrun are
`quint-check-*`, the directed/random ITF runs and replays, negative Quint probes, bench and
mutations.

## Retry note (verify attempt 6)

The only failing step in .raven/layout-check.log was replay-build-none: layout/replay/main.odin used a nonexistent q.type_err. It now builds the error as q.in_field(q.Decode_Fault{.Type_Mismatch, "unknown operation", 0}, "op"), matching vendor/raven/quint-odin (Decode_Error is Maybe(Decode_Fault)). Every earlier step in that log passed (Lean, unit tests in -o:none and -o:speed, scene comparisons, Quint check/run/simulate). The coordinator must rerun `python3 -B layout/check.py > .raven/layout-check.log 2>&1` to confirm: replay build, directed/random ITF replay and the targeted mutations have not run since the fix.

## Retry note (verify attempt 7)

The only failing gate in .raven/layout-check.log was bench: the four wrap-y workloads reused the Row-based wrapping(n) builder with primary=.Y, which the validator correctly rejects (Incompatible_Option, field Wrap, axis X: wrap must lie along the request primary axis). Production logic is unchanged. layout/bench/main.odin now has wrapping_y(n), a wrapping Column with swapped leaf extents, used for wrap-y-N. Every earlier gate in that log passed (Lean, units in -o:none and -o:speed, oracle comparison, scene, Quint check/run/replay, negative probes, bench timing, zero allocation calls).

**Not verified:** running python3 -B layout/check.py was refused for approval in this shell, so the bench fix and the mutation stage remain unrun. The coordinator must rerun it and read the first failure.

## Retry 9: failed-update mutation control

Blocker from .raven/layout-check.log: control failed-update-corrupts-mutant exited 0 (expected failure). Cause: the mutation anchored on the Output_Capacity return in validate_request, which failed_updates_preserve_publication never reaches (its cases are invalid geometry, bad scale, late precision failure, empty tree). The mutant therefore behaved like the baseline. This was a control defect, not a production defect.

Decision: check.py now mutates the common early-failure return in update() (the validate_request failure branch) by adding pub.used = 0 before return d. The test exercises that branch with three of its four failing cases and asserts e.pub.used is unchanged, so the mutant should fail on the named test. Production code and tests are unchanged, and the unmodified baseline still runs first.

**Not verified:** python3 -B layout/check.py was again refused for approval in this shell, so the new anchor has not been run. The coordinator must rerun it and read the first failure.

## Distinguishing examples (this is not CSS flexbox)

1. **Growth never shrinks.** Two children with bases 6 and 6 in a 10 point row stay 6 and 6 and
   overflow at the end. CSS `flex-shrink: 1` would shrink both to 5.
2. **Capacity is `max - base`, water-filled.** Weights 100 and 200 with capacities 1000 and 10 and
   15 free ticks give 5 and 10 (the second child saturates and the first takes the remainder).
   Shares are exact rational water-filling rounded by prefix differences so they sum to the spend,
   not per-item rounding of an iterative redistribution.
3. **The break test is strict and breaks precede growth.** Bases 4 and 5 with gap 1 stay on one
   line at width 10 and wrap at 9.99609375 even if both snap to 10 pixels. Lines are packed at
   their natural height and extra cross space trails the last line (CSS `align-content` defaults
   to stretching lines).
4. **Three equal flexible children across 10 points** snap to internal edges 3 and 7 at 1x and
   3.5 and 6.5 at 2x. Neighbours share one snapped edge, so there is no gap or overlap.
5. **Wrapping is one direction.** Only the request's primary axis wraps. A wrapping row inside a
   column needs `Stretch` or a definite width to reflow; an auto row measures as one unbroken line.
6. **No content-dependent callbacks.** A leaf's width never depends on the width it receives (no
   text reflow). A measured width is the natural preference even when placement gives less.
7. **Explicit boxes still lay out their children.** An explicit container skips only the sum for
   its own preference, so a wrapping row of explicit width 10,000,000 with two 9,000,000 wide
   children succeeds, while the same auto row fails with `Numeric_Range` at the row.
8. **Raw floats versus ticks.** Width `1e-6` with height 720 is a valid raw Emaki canvas but
   quantizes to zero ticks, so the quantized canvas is invalid. Geometry is reported for the
   quantized value; `check.py` records every such divergence from the raw f64 reference.

## Measured performance (verified run, `.raven/layout._tmmbhgz/logs/055-bench-run.log`)

`-o:speed`, Darwin arm64, 31 batches per row. `update` (`BENCH`) uses 424 bytes per slot; builder
reuse (`BUILD`, reset plus rebuild of the same tree in caller storage) uses 168 bytes per slot.

| Workload | Nodes | `update` median | `update` p95 | ns per node | `BUILD` median | `BUILD` ns per node |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| emaki 1100x720 | 21 | 3.3 us | 5.6 us | 159 | 0.44 us | 21 |
| emaki 360x240 | 21 | 3.3 us | 4.7 us | 155 | 0.42 us | 20 |
| bukko 800x600 | 12 | 4.2 us | 10.6 us | 352 | 0.25 us | 21 |
| bukko 300x200 | 12 | 3.5 us | 8.5 us | 290 | 0.27 us | 23 |
| wide, wrap, capped, deep, wrap-y at 100 | 100 | 15 to 43 us | 23 to 117 us | 148 to 432 | 1.7 to 2.1 us | 17 to 21 |
| same at 1,000 | 1,000 | 0.18 to 0.80 ms | 0.31 to 1.58 ms | 182 to 801 | 20 to 27 us | 20 to 27 |
| same at 10,000 | 10,000 | 4.9 to 19.6 ms | 8.1 to 26.8 ms | 489 to 1,965 | 0.25 to 0.48 ms | 25 to 48 |
| same at 65,535 | 65,535 | 21.2 to 98.5 ms | 47.9 to 154 ms | 323 to 1,503 | 2.1 to 2.3 ms | 32 to 35 |

`ALLOC success_calls=0 failure_calls=0 control_calls=1`: the success and failure paths of `update`
and the builder-reuse batches make no allocator call; the single control call proves the counter
is live. These are one machine's measurements (the `capped` and `wide` workloads are the slowest
because every unit of capacity forces the 64-step level search), not a latency claim.
