# Scene painter tests and evidence

**Update (review repair):** run `scene-paint-check.n5ib19kt` executed the earlier 82 tests (debug and speed) and the full gate
successfully. Added since and not yet executed: `batch_boundary_quads`, `batch_boundary_labels` (127/128/129 boundaries, real pixels,
capture and draw), `alloc_warm_paths_tracked`, extended `native_check_rows` (nil texture, height mismatch, memoryless, multisample, array),
probes for `hooks_armed`/`Mode_Observed`/`Key_Observed`, allocator-level counted bench and smoke leak tracking, real machine/device
identity in bench rows and manifest. See implementation.md "Review repair".

**Historical status (first handoff): nothing in this file had been executed.** The tester shell denied `odin`, `mise`,
`python3`, `quint` and `lean` (each returned "requires approval"), so per AGENTS.md the tester
worked with file tools only. Every command below is *unchecked*; the coordinator must run them.
No pass, fail, timing or pixel result may be claimed from this document. The only evidence
produced here is a static review.

## Reproducible commands (repo root)

Full gate (proof, oracle, Quint directed + random replay, builds, tests in debug and speed with
`-vet`, Metal validation and bad memory fatal, smoke, benchmark, then 11 negative controls):

    mise exec -- python -B scene_paint/check.py

Outputs: `.raven/scene-paint-check.log` (index of every command log, `STATUS`/`COMPLETE` lines) and
`.raven/scene-paint-check.<id>/` (logs/, bin/, pixels/<mode>/, quint/, lean/, mut/, bench/,
manifest.json). A run without a `COMPLETE run=<id> exit=0` line is missing evidence. On a failure
read the index, then the named per-command log, before retrying.

Single pieces (all under `.raven`, never under the source tree):

    # unit tests, one mode, one test thread
    mkdir -p .raven/sp-manual && SCENE_PAINT_ORACLE=.raven/sp-manual/oracle.txt \
      SCENE_PAINT_EVIDENCE=.raven/sp-manual/pixels \
      odin test scene_paint -vet -debug -o:none -out:.raven/sp-manual/unit \
      -define:SCENE_PAINT_TEST_HOOKS=true -define:ODIN_TEST_TRACK_MEMORY=true \
      -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
    # (create oracle.txt first: lean --run scene_paint/ContractDriver.lean > .raven/sp-manual/oracle.txt)
    .raven/raven lean prove scene_paint/Contract.lean
    .raven/raven quint check scene_paint/painter.qnt
    odin build scene_paint/consumer -vet -o:speed -out:.raven/sp-manual/consumer
    odin build scene_paint/smoke -vet -o:speed -out:.raven/sp-manual/smoke

## Coverage map (what each test is meant to show)

| Concern | Tests / artifact |
| --- | --- |
| Decisions equal the Lean oracle (1631 rows) | `oracle_layout`, `oracle_capacity`, `oracle_generation`, `oracle_clip`, `oracle_admission`, `oracle_complete` |
| Hand-written boundaries independent of the oracle | `boundary_*`, `layout_decisions`, `capture_axis_rounding`, `admit_*` |
| 1x/2x, labels on/off, inside/outside clip, non-Latin | `pixels_labels_pairs_1x/2x`, `pixels_non_latin_ink`, `pixels_clip_fractional_edges` |
| Overlap and label order | `pixels_label_order`, `pixels_clear_and_fills` |
| Draw equals capture (same compositor) | `pixels_draw_equals_capture`, `draw_warm_redraws_identical_and_match_capture` |
| Stability, resize, repeated redraw | `stability_*`, `resize_small_large_small_recovers_bytes`, `repeated_redraw_is_byte_identical` |
| Hit-test edges before/after paint | `hit_edges_before_after_paint`, `hit_vs_pixel_coverage` |
| Stale generations, capacity, empty/degenerate frames | `stale_generation_rejected`, `inclusive_capacity_boundaries`, `empty_and_degenerate_frames` |
| Allocation / fault injection, leaks | `alloc_sweep_*`, `leak_no_residue_after_destroy`, `draw_rejection_preserves_publication` |
| Frame ownership, abandon, outstanding frames | `draw_multiple_outstanding_frames_*`, `draw_abandon_then_reuse` |
| Adapter lifecycle (not in the Quint replay) | `adapter_*` in `adapter_test.odin` |
| Model vs real transitions | `replay/` over 14 directed + 100 random ITF traces, plus strict negative fixtures |
| Real consumer / smoke / warm benchmark | `consumer/`, `smoke/`, `bench/` |
| Private surface hidden from clients | 15 compile-fail probes under `probes/` |

Pixel evidence: each paired test writes raw tight BGRA files and a JSON record
(`scene-paint-pixel-evidence-1`) under `SCENE_PAINT_EVIDENCE`. The gate re-hashes every raw file and,
as added by the tester, requires at least 4 pairs whose two images differ and at least 8 distinct
images, so a run of blank or identical frames cannot pass.

## Tester changes

- `check.py`: `check_pixel_evidence` now also rejects evidence with fewer than 4 differing pairs or
  fewer than 8 distinct images, and records `pixel_differing_pairs_<mode>`. No production, model or
  proof file was changed. The check is uncompiled and unrun.

## Static review findings (unverified; no execution)

1. **Likely first-compile risk, `paint.odin` `key_hash`:** the nested `mix :: proc(h: u64, v: u64)`
   reuses the name `h` of the enclosing local. If `-vet` (shadowing) flags it the build fails.
   Renaming the parameter would fix it; production was not touched per instructions.
2. **Admission order matches `design.md`** as read: painter, mode, scene, generation, geometry, clear,
   then capture dimensions or draw metrics and native checks, scale, label count, projection, label
   scale, labels. Cold bind happens only after admission and rolls back on failure; adapter
   bindings are preserved. No divergence found.
3. **Cleanup ordering in `capture`** (LIFO defers: staged resources and cache first, then cold
   unbind) and publication after completion look consistent. A failed capture returns zero `Pixels`.
4. **Dependency closure and production import sets in `check.py`** agree with the actual imports of
   `ui`, `bridge`, `metal`, `text` and `window` (all local imports are among `metal` and `ui`).
5. **Not coverable on this hardware:** the discrete-GPU managed-texture sprite upload path, and
   visibility (the smoke test shows execution and completion only).
6. **Judgment call carried from implementation:** labels are validated per label in slice order.
   The all-input-checks-first reading is not implemented and not tested.

## Missing evidence

Everything dynamic: compilation, `-vet`, the Lean proof and axiom audit, oracle comparison, Quint
typecheck and random/directed traces, Odin replay, unit tests in both modes, Metal validation, memory
tracking, pixel records, consumer and smoke runs, benchmarks and all 11 negative controls. The first
run will probably need compile fixes (see the implementation record's list); rerun the gate after.

## Retry status (second tester pass)

- Finding 1 above (`key_hash` shadowing) was fixed by the implementer (`h` renamed `acc`). Not recompiled.
- `Contract.lean` lint/deprecation fixes were reviewed statically: the five unused hypotheses are `_`-prefixed
  (lines 64, 70, 75, 91, 133) and `gen_next_rejected`/`gen_next_accepted` now use `simp [hne]`/`simp [hok]`.
  Whether those `simp` calls close the goals is unverified.
- `mise exec -- python -B scene_paint/check.py` and `python3 -B scene_paint/check.py` were both refused by the
  sandbox ("requires approval"), so no new run or log exists. The latest log,
  `.raven/scene-paint-check.log` (run `scene-paint-check.nim1sjra`, exit 1), stops at `lean-prove` (step 5).
- Still unrun: Lean proof, oracle comparison, Quint typecheck/replay, Odin builds and tests (debug and speed),
  consumer, smoke test, benchmark and the 11 negative controls.

Reproduce with: `mise exec -- python -B scene_paint/check.py` from the repo root, then read
`.raven/scene-paint-check.log` and the per-command logs it indexes.

## Retry status (third tester pass)

- Latest log: run `scene-paint-check.a2zs73_7`, exit 1 at `package-debug` (step 12): `local closure ... adds ['paths']`.
  Before that, exit 0 for Lean prove/olean/driver, Quint typecheck, directed `quint test`, random `quint run`
  and the debug package build. So the proof, model and baseline package compile are evidenced by that run;
  everything after is not.
- Cause confirmed by reading sources: `text/interleave_test.odin:16` imports `../paths`; no `scene_paint` file does.
  Odin parses the `_test.odin` files of imported packages, so the export lists `paths` sources.
- Reviewed the `check_closure` / `parse_only_importers` repair (`check.py:363-411`). It accepts an extra directory
  only when every importer is a `_test.odin` file in a reviewed dependency package, and rejects any production
  or root-package importer. `paths` itself imports only `metal`, which is already in the closure. The logic
  looks correct; I found no weakening of the invariant. It is not executed.
- The shell refused `mise exec -- python -B scene_paint/check.py` ("requires approval"), so there is no new run.
- Still unrun: Odin tests (debug/speed, `-vet`, fatal bad memory), consumer, smoke, bench builds, Quint
  replay against Odin, and the 11 negative controls.

Reproduce: `mise exec -- python -B scene_paint/check.py` from the repo root, then read `.raven/scene-paint-check.log`.

## Retry status (fourth tester pass)

- Latest log: run `scene-paint-check.71i5kfpj`, exit 1 at `consumer-test-debug` (step 16), a syntax error at
  `lifecycle_test.odin:211` (bare `[4]int{...}` literal in an `if` header). Steps 001-015 exited 0: Lean prove/olean/driver,
  Quint typecheck/directed/random, package, hooks and consumer debug builds, and otool. So the closure repair is evidenced.
- Reviewed the fix: the literal is now parenthesized and the assertion is unchanged. A regex sweep of every `if`/`for`/`switch`
  header under `scene_paint/` found no other unparenthesized composite literal (remaining matches sit inside call parentheses
  or are already wrapped).
- The sandbox again refused `mise exec -- python -B scene_paint/check.py` ("requires approval"), so there is no new run.
  I changed no test, check.py or production file this pass.
- Still unrun: consumer tests, package tests in debug and speed (`-vet`, fatal bad memory), speed builds, Quint replay against
  Odin, smoke, benchmark and the 11 negative controls. More first-compile blockers are likely in those.

Reproduce: `mise exec -- python -B scene_paint/check.py` from the repo root, then read `.raven/scene-paint-check.log`.

## Retry status (fifth tester pass)

- Latest log: run `scene-paint-check.6ir3ewr7`, exit 1 at `consumer-test-debug` (step 16): `c2_support_test.odin(103:2)
  Direct shadowing of the named return value 'px'`. Steps 001-015 exited 0 (Lean prove/olean/driver, Quint typecheck/directed/random,
  package, hooks and consumer debug builds, otool).
- Reviewed the fix in `c2_cap_raw` (`err: Error` declared first, `px, err = capture(...)`). It is correct and no assertion changed.
- Swept every proc with named results in `scene_paint/**/*.odin` for a top-scope `:=` that redeclares a result name
  (`ff, img, px, picks, out, err, sp, idx, us, ok`). No other direct shadowing found. Odin reports checker errors together, and
  the failed log showed this as the only one, so the rest of the test package probably type-checks. That is an inference, not evidence.
- The sandbox refused `mise exec -- python -B scene_paint/check.py` and `odin version` ("requires approval"), so there is no new run.
  I changed no test, check.py, model, proof or production file this pass.
- Still unrun: consumer test, package tests in debug and speed (`-vet`, fatal bad memory), speed builds, Quint replay against Odin,
  smoke, benchmark and the 11 negative controls. Runtime test failures are unknown.

## Latest pass (after implementer Retry 7)

- The tester shell refused `mise exec -- python -B scene_paint/check.py` ("requires approval"), so no command was run by the tester.
- Latest log: run `scene-paint-check.07e04ik8`, `COMPLETE exit=1 commands=50`. Checks 001-049 exited as expected: Lean, Quint,
  debug and speed builds, consumer tests and runs, closure and reverse-dependency checks, the 15 compile-fail probes (exit 1 as
  expected), `unit-debug` (exit 0) and the replay build.
- Check 050 `replay-directed-debug` failed. Seven directed traces replayed ok, then `modeConflictTest` step 7 (`capture` returns
  `Not_Ready` while a draw is pending) hit the harness assertion "capture must not touch a pending draw command".
- Reviewed the fix in `replay/main.odin` `do_capture`. It compares `s.has_pending` with `pending_before` and fails only if it changed.
  The model row still expects `res=Not_Ready` and `pending=1`, so the invariant is not weakened. Production code is unchanged.
- Missing evidence (nothing has run since the fix): the remaining directed traces, random replay, `unit-speed`, window smoke,
  benchmark and the 11 negative controls. Treat the gate as passing only when `.raven/scene-paint-check.log` ends with
  `COMPLETE run=<id> exit=0`.

Reproduce: `mise exec -- python -B scene_paint/check.py` from the repo root, then read `.raven/scene-paint-check.log`.

## Latest pass (after implementer Retry 8)

- The tester shell refused `mise exec -- python -B scene_paint/check.py` ("requires approval"), so no command was run by the tester.
- Latest log: run `scene-paint-check.yetv5axh`, `COMPLETE exit=1 commands=87`. Checks 001-086 exited as expected, including Lean,
  Quint, unit and replay in debug and speed, the compile-fail probes, the negative controls, the smoke test and the plain benchmark.
- Check 087 `build-bench-counted-speed` failed: `bench/main.odin(242:3) Redeclaration of 'c'`.
- Reviewed the fix by reading `bench/main.odin`. The capture-phase block now declares `cc` (lines 241-250). `cc` is used only there,
  and the draw-phase `c` is unchanged. No assertion was weakened: the counted checks still require zero pipeline, sprite, scratch,
  target and buffer creation on warm reuse, `Output_New == iters` and `Wait == iters` for capture. Production code is unchanged.
- Missing evidence (nothing has run since the fix): `build-bench-counted-speed`, `bench-counted-run` (expects `BENCH_DONE counted=1`),
  and any check.py stage after them. Treat the gate as passing only when `.raven/scene-paint-check.log` ends with
  `COMPLETE run=<id> exit=0`.
- `scene_paint/review.md` does not exist; only `design-review.md` does.

Reproduce: `mise exec -- python -B scene_paint/check.py` from the repo root, then read `.raven/scene-paint-check.log`.

## Latest pass (after implementer Retry 9)

- The tester shell again refused `mise exec -- python -B scene_paint/check.py` ("requires approval"); no command was run by the tester.
- Latest log: run `scene-paint-check.dic9fiom`, `COMPLETE exit=1 commands=89`. Checks 001-088 exited as expected (Lean, Quint,
  unit and replay in debug and speed, probes, smoke, plain and counted benchmark).
- Check 089 `control-layout-guard-baseline` failed with a build error: `text/interleave_test.odin` imports `../paths`, which the
  mutation copy did not link.
- Reviewed the fix by reading `mutation_copy` in `check.py` (lines 792-800): `paths` is now symlinked read-only beside `bridge`,
  `metal`, `text`, `ui`, `window`. Mutations still apply only to the copied `scene_paint`. No production code, proof, model or
  assertion changed.
- Missing evidence: every negative control after 088 (each a clean baseline, then one targeted mutation) and any later stage.
  The gate passes only when `.raven/scene-paint-check.log` ends with `COMPLETE run=<id> exit=0`.

Reproduce: `mise exec -- python -B scene_paint/check.py` from the repo root, then read `.raven/scene-paint-check.log`.

## Latest pass (after implementer Retry 10)

- The tester shell again refused `mise exec -- python -B scene_paint/check.py` ("requires approval"); no command was run.
- Latest log: run `scene-paint-check.hvzm4gdm`, `COMPLETE exit=1 commands=100`. Checks 001-099 behaved as expected;
  check 100 `control-reverse-labels-mutant` exited 0, so that negative control was ineffective.
- Reviewed the implementer's Retry 10 assertion in `pixels_label_order` and replaced it. The distance-majority vote
  (`a_q > a_p`) could fail on the real painter: CJK strokes are thin, so the later label's coverage on overlap pixels is often
  below 0.5 and the earlier label would win the vote. The replacement is exact: at every overlap pixel where the later label's
  solo pixel is fully covered (alpha 255, saturated channel >= 253), source-over must give that solo pixel within 3 levels, for
  both `[p,q]` and `[q,p]`. It also requires at least one such pixel, so an empty fixture cannot pass. Only
  `scene_paint/pixels_test.odin` changed; the invariant is stricter, not weaker, and no production code changed.
- Not verified: the replacement compiles and passes against the real painter, that fully covered overlap pixels exist for this
  fixture (the `checked > 0` assertion will say so if not), that the reverse-labels mutant now fails, and every stage after 099.
  The gate passes only when `.raven/scene-paint-check.log` ends with `COMPLETE run=<id> exit=0`.

Reproduce: `mise exec -- python -B scene_paint/check.py` from the repo root, then read `.raven/scene-paint-check.log`.

## Latest pass (after implementer Retry 11)

- The tester shell refused `mise exec -- python -B scene_paint/check.py` ("requires approval"); no gate command was run, and later `python3`/`grep` probes were also refused.
- Latest log: run `scene-paint-check.65kfyrbr`, `COMPLETE exit=1 commands=100`. Only check 100 `control-reverse-labels-mutant` was wrong (exit 0, expected failure).
- Static review of the Retry 11 fix: the `reverse-labels` control in `check.py` (about line 853) now anchors at the end of `build_draws` in `paint.odin` (lines 796-812). `build_draws` is the shared helper used by both the window path (`paint.odin:845`) and the capture path (`native.odin:206`), so the mutant now alters captured pixels. The tests, model, proofs and production are unchanged. I did not confirm that the anchor text is unique in `paint.odin`; the control helper should fail loudly if it is not found.
- Not verified: that the mutant now fails `pixels_label_order`, and that the whole gate passes. The gate passes only when `.raven/scene-paint-check.log` ends with `COMPLETE run=<id> exit=0`.

Reproduce: `mise exec -- python -B scene_paint/check.py` from the repo root, then read `.raven/scene-paint-check.log`.

## Latest pass (after implementer Retry 12)

- The tester shell refused `mise exec -- python -B scene_paint/check.py` ("requires approval"); no gate command was run.
- Latest log: run `scene-paint-check.3vsqjvsj`, `COMPLETE exit=1 commands=102`. Checks 001-101 behaved as expected, including `control-reverse-labels-mutant` (exit 1, expected failure). Only check 102 `control-bypass-cache-key-mutant` was wrong (exit 0, expected failure).
- Static review of the Retry 12 fix: `key_equal` tests `a.hash == b.hash` first and `key_hash` mixes the tint, so removing only `a.tint ==` changed nothing. The control now also removes the tint loop from `key_hash`. I compared both edit strings with `paint.odin` (lines 559-561 and 584) and they match byte for byte. With the tint gone from both, a half-alpha label `Hi` would reuse the white sprite, so `cache_key_tint_change_misses` would see `hm()` of `{2, 1}` instead of `{1, 2}` and fail. The test, production code, model and proofs are unchanged, and no invariant is weakened.
- Not verified: that the mutant now fails inside that test, and checks 103 onward (`leak-owned-allocation` and the theorem-break control). The gate passes only when `.raven/scene-paint-check.log` ends with `COMPLETE run=<id> exit=0`.

Reproduce: `mise exec -- python -B scene_paint/check.py` from the repo root, then read `.raven/scene-paint-check.log`.

## Latest pass (after implementer review repair)

- The tester shell refused `mise exec -- python -B scene_paint/check.py` ("requires approval"; a variant with `$?` was refused too), so no gate command ran.
  The newest completed log is run `scene-paint-check.n5ib19kt`, `COMPLETE exit=0 commands=110`. It predates the review repair, so it is not evidence for the new code.
- Static review of the new `batch_test.odin` found one compile error and fixed it in the test only. Line 94 had a bare `[4]int{...}` literal in an `if` header
  (`if pixel_at(...) != [4]int{0, 0, 0, 255} {`), the same syntax error that stopped run `71i5kfpj` at `lifecycle_test.odin:211`. It is now parenthesized with the assertion unchanged.
  A grep of every `if`/`for`/`switch` header under `scene_paint/*.odin` found no other bare array literal.
- Checked by reading: every helper `batch_test.odin` calls exists in `fixture_test.odin` with a matching signature; the `Label` field names match `paint.odin`;
  the 129 fills fit the 40x16 grid (2-px slots, 20 per row); the 130 text/tint pairs give unique cache keys for 129 labels.
- No production code, model, proof or `check.py` changed in this pass.
- Still unrun, so unverified: compilation under `-vet`, `batch_boundary_quads`/`batch_boundary_labels` (assumes ui accepts 129 fills and the atlas holds 129 sprites),
  `alloc_warm_paths_tracked`, the extended `native_check_rows`, the new compile-fail probes, the allocator-level counted bench, the smoke leak check,
  bench machine/device identity, and the log-index change. The gate passes only when `.raven/scene-paint-check.log` ends with `COMPLETE run=<id> exit=0`.

Reproduce: `mise exec -- python -B scene_paint/check.py > .raven/scene-paint-check.log 2>&1` from the repo root, then read the log and the per-command logs it indexes.
