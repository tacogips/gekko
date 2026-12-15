# Atlas independent test record

Status (latest pass): **the last gate run `.raven/atlas.0kjrkj_6` passed all stages before `lean-prove` and failed there only on a deprecated `if_false` simp argument at `Atlas.lean:949`, now removed and unverified; stages after `lean-prove` have not run since the B3/B4 sources were added. Sources complete but not executed by this worker. The last coordinator run (`.raven/atlas.gslquuqs`) reached the interleave closure check and failed only there (test files of `paths`/`text` listed beside imports); `check.py` now tolerates them. Rig readback is now a test-owned blit from a Private target.**
New and unrun: `review_test.odin`, `atlas/interleave`, oracle and independent `.Record` checks, upload/draw precedence rows
(`SUITES` upload 7176, draw 153), replay `REPLAY_DEVICES` report. Run `mise exec -- python3 -B atlas/check.py`.
In this worker's shell `mise`, `odin` and `python3` need approval that was not granted, so this
pass ran nothing. Evidence comes from the coordinator's last run,
`.raven/atlas-check.log` (evidence dir `.raven/atlas.2bbg78y2/`, exit 1):

- Passed in that run: closure, external consumer (real Metal readback, `outstanding=0`), dependency
  gates, Lean proofs and axiom audit, driver oracle, Quint, directed and random ITF replay,
  `unit-none` (`-vet -o:none`, 30+ tests incl. oracle comparisons), and every mutation control
  before `omit-restore`.
- Failed: `control omit-restore: the mutant did not reach the test summary`. Cause was the mutant
  (`if false {` left local `full` unused, rejected by `-vet`), not production code. `check.py` now
  uses `if run.bound_sc != full && false {`; `full` is still used on `atlas.odin:726`, so it builds.
  **Unverified until rerun.**
- Never executed in any pass: controls `shader-origin`, `blend-dest`, `uniform-miss`,
  `alias-check`, `scissor-bound`, `upload-pitch`, `blend-source`, `init-temp-release`; the
  `unit-speed` gate; anything after the controls.
- This pass checked by reading that every remaining mutation anchor still occurs exactly once in
  its target file (`apply_once` requires that), e.g. `atlas.odin:575`, `:645`, `:707`,
  `checks.odin:99`, and `atlas.metal:53` for `- in.origin;`. Production sources were not changed.

### Newest test pass (static only, no execution)

`mise exec -- python3 -B atlas/check.py > .raven/atlas-check.log 2>&1` and
`.raven/raven lean prove atlas/Atlas.lean` were both refused ("requires approval"), so nothing ran
and **the gate is not known to pass**. A grep of `atlas/Atlas.lean` found no `sorry`, `by_contra`,
`nlinarith`, `split_ifs` or `if_false`/`if_pos`. One `if_neg` remains at line 1372, but only in the
second branch of a `first` combinator after `simp [plan, hne]; done`, so it is elaborated only if
the first branch fails. No test, invariant or production file was changed. Open: the
`lean-prove` fix at `Atlas.lean:949` is unverified, and every later stage is unrun against the
B3/B4 sources. The coordinator must run the command above.

### Previous test pass (static only)

This pass tried `mise exec -- python3 -B atlas/check.py > .raven/atlas-check-test1.log 2>&1` from the
repo root. The shell refused it ("requires approval"), so **no command ran and there is no new
evidence**. No production file and no invariant was changed. I re-read the latest Lean repairs
(`upload_endpoint_iff`, `split_flush`, `split_cont`, `runLen_spec`, `runs_replicate`) and found no
obvious error, but only `.raven/raven lean prove atlas/Atlas.lean` can confirm them.
Still unexecuted since the sources were added: every stage after `lean-prove`, i.e. driver oracle,
Quint and ITF replay, `unit-none`/`unit-speed`, `interleave`, consumer Private-blit readback,
`review_test.odin` and all mutation controls from `omit-restore` onward.
The coordinator must run the command above and read the first failing log under
`.raven/atlas.<id>/logs/`.

Older notes below describe earlier passes and say "not executed"; treat the status above as current.

## Commands (repository root, in this order)

```
mise exec -- python3 -B atlas/check.py
```

The gate prints `evidence: .raven/atlas.<id>/`. That directory holds every log, binary, the
manifest, the Lean oracle, the actual rows, the ITF traces, the mutation copies and
`manifest.json`. Keep the final exit status and the log path as evidence. When the gate fails,
run one layer by hand (`<id>` is the evidence directory):

```
# unit tests, both optimization modes, with real Metal readback
MTL_DEBUG_LAYER=1 ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
  odin test atlas -vet -o:none  -out:.raven/atlas.<id>/bin/unit-none  -define:ATLAS_TEST_HOOKS=true \
  -define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1
# same with -o:speed
# a single test: add -define:ODIN_TEST_NAMES=gekko_atlas.independent_event_replay
```

The oracle tests (`oracle_*`) need `ATLAS_CASES`, `ATLAS_ORACLE` and `ATLAS_ACTUALS`, which only
`check.py` produces. Running them by hand without these variables fails by design.

## What this pass added

All additions are tests or gate entries. No production file was edited.

| Where | Addition |
| --- | --- |
| `atlas/independent_test.odin` | seven new real-Metal tests (below) |
| `atlas/atlas_test.odin` | two fixes to existing tests (below) |
| `atlas/check.py` | the new file's reviewed import set, and five more mutation controls |

### Fixes to existing tests (probable compile or logic errors, found by reading)

1. `preflight_rejections` compared `view == (Prepared{})`. `Prepared` has slice fields, and Odin
   cannot compare slices with `==`, so this very likely did not compile. It now uses
   `ind_view_is_zero`, which tests every field.
2. The "source aliases the target" case copied `g.pages` into `fake`. The copy's slot had no hook
   tag, so `tag_foreign_slot` would have returned `.Foreign` before the alias check, and the case
   expects `.Bad_Input`. `fake[2]` is now tagged to the pipeline's device. The alias mutation
   control would otherwise never have seen the alias branch.

3. (second pass) `independent_test.odin` imported `vendor:darwin/Metal` as `MTL` but never used it.
   `-vet` rejects unused imports, so the file would not have compiled. The import is removed and
   the file's reviewed import set in `check.py` (`ALLOWED_IMPORTS` entry for
   `atlas/independent_test.odin`) was updated to match. Every other import in every atlas source
   was checked against its use by grep; all are used.

Second-pass static review of `atlas.odin`, `checks.odin` and `hooks.odin` found no other defect:
the `drawPrimitives` overloads (plain, instanced, base-instance) and `setVertexBytes` slice form
match the frozen reference `encode.odin`, `atlas/atlas.metal` is byte-identical to the frozen
`atlas.metal` (`cmp`), and the Gekko `gpu` signatures used (`encoder_extent`, `restore_full`,
`retain_device`, `release_device`, `release_texture`, `ready`, `unified_memory`) match. This is
reading, not execution. In this pass `mise exec -- python3 -B atlas/check.py` again required
approval and was not run.

4. (third pass) The implementer added `without_banner()` to `check.py` so the benign
   `Metal API Validation Enabled` line (printed by `MTL_DEBUG_LAYER=1`) no longer trips the
   diagnostic scan. Read against the code: the pattern strips only whole lines ending in that
   banner, and the scans for `validation`, `failed assertion`, `mtldebug`, `memory leak` and `skipp`
   still run on everything else. No test name or test message contains `validation` or `skipp`, so
   unit-test logs cannot trip the scan by accident. Not executed: `mise`, `python3 -B` (including
   `-m py_compile`) and `odin` each required approval again, so the gate has still not run past the
   consumer stage and nothing was compiled. Production was not changed.

5. (fourth pass) Read the repaired `atlas/Atlas.lean` against the failed `lean-prove` log of
   `.raven/atlas.q2n7mlpd`. No Mathlib-only tactic, `by_contra`, `if_pos` or `if_neg` remains. The
   `omega` calls that meet `(len - offset - 4 * w) / stride` and `(h - 1) * stride` rely on omega
   treating non-literal division and products as atoms. The atoms match syntactically between
   `upload_ok_iff`, `rows_fit_iff` and the unfolded `uploadSpan`. Unverified Lean risks, in the
   order I would check them if `lean-prove` fails again:
   - `rows_fit_iff`: the `Int.le_ediv_iff_mul_le` / `Int.le_ediv_iff_mul_le'` alternatives.
   - `split_flatten` and `split_good`: whether `simp only [split]` unfolds the `if` for the
     two-cons case, and termination of `split` (well-founded on the second list).
   - `runLen_le`: `repeat' split` followed by `omega` over the `rfl` length fact.
   Nothing was run. `mise`, `python3 -B` and `odin` again needed approval. Tests and production
   were not changed in this pass; only this record was.

### New tests

Each expectation is derived from the input draws or from a model in the test file, never from a
production decision.

| Test | Independent oracle | Covers |
| --- | --- | --- |
| `independent_event_replay` | `ind_verify_events` rebuilds the expected encoder program from the input draws and the captured native calls: every record uploaded once, in order, drawn under the page and scissor its input names; no redundant texture or scissor write; maximal equal-scissor runs; scissor restored at the end of each span; measured totals equal to the reported `Stats`. | batch boundaries 1, 2, 3, 84, 85, 86, 169..171, 255, 256, 300; one span, three uneven spans, one record per span; mixed pages and scissors; measured encoder counters |
| `independent_pixels_batch_boundaries` | `expected_opaque` (page pattern and draw list) | 84, 85, 86, 170, 171, 255 records, whole and split at the cap, with negative origins and partial clips |
| `independent_translucent_partial_clip` | per-draw premultiplied source-over model, rounded to UNorm8 per draw, tolerance one level per covering draw and none for untouched pixels | premultiplication, blend factors and ordering (A/B/A), partial scissors, negative origin, 100 disjoint sprites across the 85-record cap, split-at-cap image equal to whole-span image |
| `independent_rect_pages_nonsquare_target` | `expected_opaque` | 24x8 and 5x31 pages, 100x37 target, last row, column and texel (no neighbour bleed), exact corner fit, negative origin, right and top clips, native properties of created textures (size, format, Shared storage, shader read, one level, one sample, 2D, device) |
| `independent_out_of_order_spans` | concatenation of the emitted spans | spans emitted out of order and repeated, one pipeline bind per span, `draws` total |
| `independent_corner_scissors` | `expected_opaque` | one-pixel scissors at all four extreme target corners; one batch and one span per draw give the same image |
| `independent_upload_pitch_ceiling` | texel-by-texel model of the page | stride exactly `MAX_PITCH`, exact tail accepted, one byte short refused, one step above the ceiling `Unsupported`, refused calls never reach `replaceRegion`, texels outside the region untouched |

### New mutation controls in `check.py`

Each runs on a private copy under the evidence directory. The unchanged copy must pass first with
the same test selection, then exactly one edit must fail that test with the named diagnostic.

| Control | Edit | Test | Diagnostic |
| --- | --- | --- | --- |
| `uniform-miss` | never mark a batch mixed | `independent_event_replay` | `drawn under` |
| `alias-check` | skip the alias refusal | `preflight_rejections` | `source aliases the target` |
| `scissor-bound` | drop the right-edge scissor bound | `preflight_rejections` | `scissor past the target` |
| `upload-pitch` | `bytesPerRow` = tight row instead of the caller's stride | `upload_interior_pixels` | `page texel` |
| `blend-source` | source RGB factor `.SourceAlpha` instead of `.One` | `independent_translucent_partial_clip` | `pixel (` |

## Existing evidence the gate already requires

Lean proof and axiom audit, Lean oracle against production decisions (`oracle_*`), Quint
typecheck, directed and 32 random ITF traces replayed against production, external consumer
build and run, dependency closure and reverse edges, negative compiles for private names, both
optimization modes, `-vet`, `MTL_DEBUG_LAYER=1`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, a passing
baseline before every mutation control, and a pinned-source check that no control touched the
checkout. The executed-test count is taken from the sources, so the new tests are counted and a
test that does not run fails the gate.

## Known limits and risks (unverified because nothing ran)

- `-vet` includes the shadowing check. Existing tests declare nested procedures whose parameters
  reuse outer names (`place`, `check`, `delta`). If this Odin version flags that, rename them. The
  new file avoids it.
- Metal's validation layer may reject `bytesPerRow` of 65536 in `replaceRegion` for a 2x2 region.
  If `independent_upload_pitch_ceiling` fails only under `MTL_DEBUG_LAYER=1`, check that first;
  the production accept decision at exactly `MAX_PITCH` is also proved by the Lean oracle rows.
- `independent_translucent_partial_clip` allows one level of float rounding per covering draw. A
  pixel is covered by at most five draws, so the largest tolerance is five levels. Blend-factor
  and premultiplication errors differ by far more, and `blend-source` demonstrates it.
- Foreign-device behaviour is simulated with hook tags. A second physical GPU is not used, so the
  real `device != retained device` comparison is exercised only through the same-device path.
- Readback needs unified memory (`getBytes` on Shared storage). The rig fails, not skips, without it.
- `perf_report` prints timing rows only; the comparison with the frozen host is not made here.
- I did not read the frozen `.raven/atlas-reference` sources. The gate compares only the shader byte-for-byte.

## Fifth pass (after implementer "Retry 4")

Status: **still not executed.** `mise exec -- python3 -B atlas/check.py`, `python3 -B -c ...` (syntax
check) and `odin` each required approval and were not granted. Evidence directories from earlier
runs: `.raven/atlas.q2n7mlpd`, `.raven/atlas.x2oqmlcm`, `.raven/atlas.xnm84z4z`. The last
reported progress is the passed dependency gates, Lean proof (axiom audit, 174 declarations) and
olean publish, then a `lean-driver` failure.

1. Read the Retry 4 fix in `atlas/AtlasDriver.lean:74`. The manifest filter is now
   `fun l => l ≠ ""`, with no `String.trim`. Every other library call in the file (`splitOn`,
   `filter`, `toInt?`, `mapM`, `toNat`, `intercalate`, `IO.getEnv`, `IO.FS.readFile`) is core Lean.
   `fail` is only used in `IO` positions, and the unused-variable lint (`-DwarningAsError=true`)
   finds no unused binding on a read. This is reading only.
2. `check.py` change (gate only, no production edit): `Harness.run` with `stdout_to` now writes
   the tool's stdout (first 20000 chars) into the step log when the exit code is nonzero. Before,
   a Lean compile error printed on stdout went only to `oracle.raw.jsonl` and the log looked
   empty. A passing run is unchanged. The edit was not syntax-checked or run; if the gate fails
   with a Python error, look at the `run` method near `stdout_to` first.
3. No test or production file changed in this pass.

Next command (repository root): `mise exec -- python3 -B atlas/check.py`. On a `lean-driver`
failure read the log named in the gate error; it now contains the compile diagnostics.
Stages that have never executed: oracle validation, Quint typecheck, ITF replay, unit tests in
both modes, external Metal readback tests, and every mutation control.

## Sixth pass (after implementer "Retry 5")

Status: **still not executed.** `mise exec -- python3 -B atlas/check.py`, `odin root` and a search of
the mise-installed `core:fmt` were each refused or blocked in this worker's shell. Nothing was
compiled. No production, Lean, Quint or `check.py` file was changed.

1. Reviewed the `oracle_test.odin` brace fix (lines 61 and 120). `{{` and `}}` are real escapes in
   Odin `fmt`, and they mix with `%d` and `%s` verbs in one format string. I confirmed this from
   vendored Raven code that does the same (`vendor/raven/ir/ir_test.odin:405`,
   `vendor/raven/ir/vectors_native.odin:263`), not from `core:fmt` itself.
2. Searched every `atlas/*.odin` and `atlas/*/main.odin` format-string call for a literal `{` or `}`
   outside an escape. None remain, so the oracle fix does not leave a second instance of the bug.
3. The oracle comparison is unchanged: the expected row text is still built independently of
   production and compared with the Lean oracle row byte for byte.

Reproduce (repository root); keep the exit status and the `evidence:` path it prints:

```
mise exec -- python3 -B atlas/check.py
```

Never executed so far: `unit-none` passing, `unit-speed`, ITF replay, Quint, and every mutation
control. The `-vet` warning at `atlas_test.odin:974` (`init(&p, &r)` keeps a stack reference) is
non-fatal and left as is.

## Seventh pass (after implementer "Retry 6")

Status: **still not executed.** `mise exec -- python3 -B atlas/check.py` required approval and was
not granted, so no exit status or new evidence directory exists for this pass. The last real run is
`.raven/atlas-check.log` (evidence `.raven/atlas.9n_grhoc`), which failed at `replay-build-none`
after passing Lean, Quint and `unit-none`. No production, test, Lean, Quint or `check.py` file was
changed in this pass.

1. Read the `#+feature dynamic-literals` fix at `atlas/replay/main.odin:2`. It follows `#+build darwin`
   and precedes `package`, the same order as `vendor/raven/replay/main.odin:1`.
2. The only map literal in the replay program is `actions` (line 422). A grep over `atlas/*.odin` and
   `atlas/*/*.odin` found no other `[dynamic]T{...}` or `map[K]V{...}` literal, so no second build
   error of this kind is expected in the replay or consumer programs.
3. The map is released by `delete(model.actions)` (line 459) on every path that reaches it.

Reproduce (repository root); keep the exit status and the `evidence:` path it prints:

```
mise exec -- python3 -B atlas/check.py
```

Never executed so far: replay runs (directed and 32 random ITF traces), `unit-speed`, the external
consumer, `independent_*` Metal readback tests, and every mutation control. The first run reaching
those stages may still surface compile errors in the new `independent_test.odin` or text-anchor
mismatches in the mutation controls; neither can be ruled out by reading.

## Eighth pass (after implementer "Retry 7")

Status: **still not executed.** `mise exec -- python3 -B atlas/check.py` required approval again
and was not granted, so there is no exit status or new evidence directory for this pass. The last
real run failed at `replay-none` with `test files in closure: vendor/raven/quint-odin/driver_test.odin,
itf_test.odin`. No production, test, Lean, Quint or replay file was changed.

1. Read `check_closure` (`atlas/check.py:646-682`). Test files are tolerated in a non-test closure
   only when their directory is `gpu`, `metal` or `vendor/raven/quint-odin`. Test files in `atlas`,
   `atlas/consumer` and `atlas/replay` still fail the gate. The directory set is still compared
   with `CLOSURES[kind]` (`replay` already lists `vendor/raven/quint-odin`), and the tolerated files
   are recorded in the manifest as `listed_dependency_test_files`. The test closure still requires
   at least one test file. No invariant is weakened.
2. This does not hide a real defect: `odin build` lists, but does not compile, `*_test.odin` files
   of imported packages.

Reproduce (repository root); keep the exit status and the `evidence:` path it prints:

```
mise exec -- python3 -B atlas/check.py > .raven/atlas-check.log 2>&1
```

Never executed so far: directed and 32 random ITF replays, `unit-speed`, the external consumer,
the `independent_*` Metal readback tests, and every mutation control.

## Ninth pass (after the B1-B5 retry; read-only review, nothing executed)

Status: **not executed.** `mise exec -- python3 -B atlas/check.py` was refused with "This command requires approval", so there is no exit status and no evidence directory. No file other than this one was changed in this pass.

Checked by reading only:
1. review_test.odin: every helper it calls exists with a matching signature; gpu.Texture aliases MTL.Texture; the MTL.TextureType numbers and the BGRA clear bytes are right; Test_Hooks has target_tag and encoder_tag.
2. interleave/main.odin: every paths.* and text.* symbol it uses exists. Argument lists were not compared with the callee signatures, so compile errors remain possible.
3. check.py interleave stage runs both modes, checks closure, otool and the INTERLEAVE line.

Unsettled by reading: implicit slice literal {alias_draw} as a []Draw argument in preflight_target_variants; Lean elaboration of the B2 theorems; mutation-control anchors after the B3/B4 edits; -vet errors in the two new Odin files.

Reproduce from the repo root and keep the exit status and evidence path:

    mise exec -- python3 -B atlas/check.py > .raven/atlas-check-test1.log 2>&1

## Tenth pass (test step after the blit readback and closure tolerance; nothing executed)

Status: **not executed.** `mise exec -- python3 -B atlas/check.py` was refused in this shell, both plain and with output redirected ("requires approval" / "can't be checked before it runs"). There is no exit status, no evidence directory and no log. Only this note changed; no source or test file was edited.

Run from the repo root in the coordinator shell, and keep the exit status, the log and the `evidence: .raven/atlas.<id>/` path:

    mise exec -- python3 -B atlas/check.py > .raven/atlas-check-test2.log 2>&1; echo exit=$?

If it fails, read the earliest `logs/NNN-*.log` in the evidence directory first.

Unconfirmed since the last real run, which failed at `omit-restore`: the blit-based `read_tex` in `rig_test.odin`, `review_test.odin`, `atlas/interleave`, the B2 Lean theorems, every mutation control after `omit-restore`, and `unit-speed`.

### Latest test pass (static only, after the `gokxv1x5` Lean repairs)

Status correction: the most recent gate run, `.raven/atlas.gokxv1x5`, failed only at `lean-prove`
(11 errors). `Atlas.lean` was then repaired by hand (`if_pos`/`if_neg`, `by_contra`,
`planChunks_facts` map-cons normalisation, `List.length_flatten`). The repairs are **unverified**.
This pass again tried `mise exec -- python3 -B atlas/check.py > .raven/atlas-check-test1.log 2>&1`;
the shell refused it ("requires approval"), so nothing ran and there is no new evidence. No production
file, test, or invariant was changed.

Still unexecuted against the B3/B4 sources: Odin builds and tests (`-vet`, `-o:none`, `-o:speed`),
Quint and ITF replay, `atlas/interleave`, the consumer Private-target blit, `review_test.odin`, and all
mutation controls from `omit-restore` onward.

Reproduce, from the repo root (needs Metal GPU, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`,
`MTL_DEBUG_LAYER=1`, which `check.py` sets):

    mise exec -- python3 -B atlas/check.py > .raven/atlas-check.log 2>&1

Read the first failing stage in the log, then `.raven/atlas.*/logs/*`. A missing check fails the gate.
