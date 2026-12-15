# Atlas implementation record

Status (latest retry, after `.raven/atlas.0kjrkj_6`): that run passed every stage through
`029-negative-hook` and failed only at `lean-prove`: `Atlas.lean:949` used the deprecated `if_false`
in a `simp only` list (an error plus an unused-argument error). It was removed; Lean reported no other
error. This worker cannot run `.raven/raven`, `odin`, `mise` or `python3`, so that fix and every stage
after `lean-prove` (Quint, replay, unit tests, interleave run, mutation controls) are **unverified**;
the coordinator must rerun `mise exec -- python -B atlas/check.py`.

Earlier retry (`.raven/atlas.gokxv1x5`): it failed only at `lean-prove` with 11
errors in `Atlas.lean`: deprecated `if_pos`/`if_neg` (now `simp` with the hypothesis), the Mathlib-only
`by_contra` (now `cases h1 : runs scs`), `omega` atoms that differed by `List.map_cons` in `jA/jB/jBD`
(now normalised with `simp only [List.map_cons] at jA jB jBD`), and `List.length_flatten` applied with
an implicit argument. These were edited by hand; `.raven/raven` is not runnable in this worker's shell,
so they are **unverified** and the coordinator must rerun the gate. Earlier status follows.

Previous status: B1-B5 sources are in place. The last gate run (`.raven/atlas.4k_b2erq`) failed
only at `lean-prove` (an `omega` gap in `upload_endpoint_iff`, deprecated `if_pos`/`if_neg`, and a
`runs_replicate` rewrite). This pass repaired those proofs by hand in `Atlas.lean`; the worker shell
denies `.raven/raven`, `odin`, `mise` and `python3`, so **the repairs are unverified**. The coordinator
must rerun `mise exec -- python -B atlas/check.py` and repair any remaining proof or later-stage errors
(steps after `lean-prove` have not run since the B3/B4 sources were added).

## Files

| File | Role |
| --- | --- |
| `atlas.odin` | Public API: `init`, `destroy`, `create`, `release`, `borrow_texture`, `upload`, `preflight`, `emit_prepared`. |
| `checks.odin` | Pure decisions (upload span, draw geometry, origin, batch flush, descriptor facts) that production calls directly and Lean proves. |
| `hooks.odin` | Test-only trace and fault hooks. `#config(ATLAS_TEST_HOOKS, false)`; with the default the hooks are inlined no-ops and the test API does not exist. |
| `atlas.metal` | Byte-identical copy of the frozen reference shader (`check.py` compares hashes). |
| `Atlas.lean`, `AtlasDriver.lean` | Proofs and the executable oracle over `ATLAS_CASES`. |
| `lifecycle.qnt` | Quint lifecycle model with directed scenario actions and a random `step`. |
| `replay/main.odin` | Replays ITF traces against the real operations. |
| `consumer/main.odin` | External consumer using only the public API, with real readback. |
| `*_test.odin` | Oracle comparison, real Metal pixel and encoder-event tests, lifecycle balance, no-heap, perf. |
| `check.py` | Fail-closed gate (see its docstring). |

## Decisions

- Atlas owns only the GPU backend: pipeline, textures, checked upload, preflight, prepared emission.
  Placement, LRU, budgets, generations and ticket policy stay in the application (Emaki).
- Dependencies are `gpu` and `metal` only; no `window`, `ui`, `bridge`, `paths`, `text` import, so the
  coordination with paths/text is by shared `gpu` handles, not by imports.
- Batch capacity is 85 records (48 bytes each, 4080 bytes, under the 4096 limit). Flush happens only
  on page change or capacity. Uniform scissor is one instanced strip; mixed scissor emits a single
  strip for a run of one and a base-instance strip for longer runs. Texture and scissor binds are
  cached; one scissor restore happens at the end, only if the scissor changed.
- Error order is fixed: None, Bad_Input, Not_Ready, Already_Live, Overflow, Foreign, Unsupported, Metal.
- Pure decisions live in `checks.odin` and are mirrored in Lean; the oracle is produced by Lean and
  compared byte for byte with canonical rows emitted from production code in tests.
- "No containment of sprite by scissor or vice versa" is read as "neither is required to contain the
  other": partial clipping and disjoint draws are accepted.
- Mutation controls run only on private copies under `.raven/atlas.<id>/mut/`.

## Replacing the Metal calls in the application

| Application call | Atlas replacement |
| --- | --- |
| create pipeline from source and states | `atlas.init(&pipeline, renderer)` / `atlas.destroy` |
| `newTextureWithDescriptor` for a page | `atlas.create(p: ^Pipeline, dst: ^Texture, size: [2]int) -> Error` / `atlas.release` |
| `texture->replaceRegion` | `atlas.upload(p: ^Pipeline, t: ^Texture, dst: Region, src: []byte, offset, stride: int) -> Error` |
| per-frame encoder checks | `atlas.preflight(p: ^Pipeline, enc: ^gpu.Encoder, target: ^gpu.Target, pixels: [2]int, textures: []Texture, draws: []Draw) -> (Prepared, Error)` |
| encoding sprite draws | `atlas.emit_prepared(view: ^Prepared, first, count: int, stats: ^Stats = nil) -> Error` inside the app's overlay pass |
| reading stats | optional `stats: ^Stats` out-parameter of `emit_prepared` (nil costs nothing) |

Region allocation, packing and eviction remain app code and must not be duplicated in atlas.

## Commands not run (coordinator must run)

- `mise exec -- python3 -B atlas/check.py` (whole gate).
- Compilation of all Odin packages under `-vet`, both `-o:none` and `-o:speed`.
- `.raven/raven lean prove atlas/Atlas.lean`, `lean olean`, the driver, and `.raven/raven quint check`.
- Directed and random ITF traces and their replay.

## Known risks and gaps

- Lean tactics and a few library lemma names (`Int.le_ediv_iff_mul_le` with a primed fallback) are unverified.
- The interleave fixture (`atlas/interleave`) and `review_test.odin` are written but uncompiled.
- Physical two-device coverage is absent; foreign-device behavior is simulated by hook tags.
- Readback assumes shared-storage unified memory.
- Performance comparison against the frozen host is pending; `perf_report` only prints PERF rows.
- `check.py` mutation anchors and diagnostic needles (e.g. `"draw 1 is"`, `"stats"`, `"field st.rel"`)
  were written against the planned test messages and must be reconciled with actual test output on first run.
- No git writes were made.

## Retry 1: verify failure repaired (decision record)

Log `.raven/atlas-check.log` (evidence `.raven/atlas.xnm84z4z`) failed at `atlas-none` with
`test files in closure: gpu/pass_test.odin, metal/*_test.odin`. Cause: `odin build -export-dependencies`
lists the `*_test.odin` files that sit beside imported dependency packages (gpu, metal) although it
never compiles them. The check was wrong, not the package: atlas's own test files were not listed.

Fix in `check_closure` (check.py): a non-test closure still fails if any test file of the package
being built (atlas, consumer, replay) or of any other directory appears; only `gpu/` and `metal/`
test files are tolerated and are recorded in the manifest as `listed_dependency_test_files`.
The test closure still requires test files. The closure directory set equality is unchanged.

Not re-run: this worker's shell denied `mise exec -- python -B atlas/check.py` (approval required).
The coordinator must rerun it and read the later gates (unit tests, replay, Lean, mutation controls),
which have never executed and may still surface the reconciliation items listed above.

## Retry 2: verify failure repaired (decision record)

Log `.raven/atlas-check.log` (evidence `.raven/atlas.4oz9ekan`) passed the closure gate and the
external consumer itself (`CONSUMER ok=1 outstanding=0 code=0`, i.e. real Metal readback matched),
then failed with `consumer-none: Metal validation diagnostics`. Cause: `MTL_DEBUG_LAYER=1` makes Metal
print the benign banner `Metal API Validation Enabled`, and the diagnostic regex matched the word
"validation". The check was wrong, not the consumer.

Fix in check.py: `without_banner()` removes only lines ending in that exact banner before the
diagnostic scan of the consumer, replay and unit-test logs. Any other text containing
`validation`, `failed assertion` or `mtldebug` still fails the gate. Production code is unchanged.

Not re-run: this worker's shell requires approval for `mise exec -- python -B atlas/check.py`.
The coordinator must rerun it. Gates after the consumer (unit tests, replay, Lean, Quint, mutation
controls) have still never executed and may surface the reconciliation items listed above.

## Retry 3: Lean proof repaired (decision record)

Log `.raven/atlas-check.log` (evidence `.raven/atlas.q2n7mlpd`) passed closure, consumer, dependency and
negative-constant gates, then failed at `lean-prove` (`logs/023-lean-prove.log`). Causes, all in
`Atlas.lean`; production code and `check.py` are unchanged:

- `split_ifs` and `nlinarith` are Mathlib tactics; this project builds against core Lean only.
  Replaced `split_ifs <;> omega` by `repeat' split` then `all_goals omega`, and the two `nlinarith`
  fallbacks by explicit `Int.mul_nonneg` / `Int.mul_le_mul_of_nonneg_{left,right}` steps.
- `by_contra` is not core: `hsame` is now proved by `omega` from the negated flush condition.
- `if_pos` / `if_neg` are deprecated and the gate treats warnings as errors: `split_flatten` and
  `split_good` now use `simp only [split]` followed by the `split` tactic (`split at hc` in the
  hypothesis case) instead of `by_cases` plus `if_pos/if_neg`.
- `List.mem_cons_self ..` and `List.mem_cons_of_mem` were replaced by `by simp` and
  `List.mem_cons.mpr (Or.inr _)` to avoid implicit/explicit signature drift.
- `hox0`/`hoy0` of `draw_local_fits` are not needed by the proof (the accepted-draw bounds already
  give both i32 limits), so they are named `_hox0`/`_hoy0` to satisfy the unused-variable linter while
  keeping the statement's domain explicit.

Not re-run: the worker shell requires approval for `.raven/raven lean prove` and `check.py`, so these
repairs were made from the error log only. The coordinator must rerun `mise exec -- python -B
atlas/check.py`. If `lean-prove` still reports an error, the first message in
`logs/*-lean-prove.log` names the line. Gates after `lean-prove` (olean publish, driver oracle,
Quint, replay, unit tests, mutation controls) have still never executed.

## Retry 4: Lean driver repaired (decision record)

Log `.raven/atlas-check.log` (evidence `.raven/atlas.0ucf2st0`) now passes `lean-prove` (axiom audit ok,
174 declarations) and `lean-olean`, then fails at `lean-driver`. The `--run` compile error landed in
`lean/oracle.raw.jsonl` (stdout) rather than the log: `String.trim` does not exist in this Lean
(`atlas/AtlasDriver.lean:74`). The manifest filter now uses `l ≠ ""` instead of `l.trim ≠ ""`. The
manifest is machine-written with no whitespace-only lines, so the decision is unchanged. Only
`AtlasDriver.lean` changed. Production code, `Atlas.lean` and `check.py` are untouched.

Not re-run: the worker shell requires approval for `check.py`. The coordinator must rerun
`mise exec -- python -B atlas/check.py`. Gates after `lean-driver` (oracle validation, Quint, replay,
unit tests, mutation controls) have still never executed. If `lean-driver` fails again, read
`.raven/atlas.*/lean/oracle.raw.jsonl` first because compile errors are written there.

## Retry 5: oracle terminal-row format repaired (decision record)

Log `.raven/atlas-check.log` (evidence `.raven/atlas.63iob9se`) passed everything through the Lean
driver and Quint, and the unit-none run reached real execution: 25 of 30 tests passed. The five
`oracle_*` tests failed in `cases_load` (`oracle_test.odin:63`) with
`want "%!(MISSING CLOSE BRACE)v\":1,..."`. Cause: the expected terminal row and the canonical row builder
were formatted with `fmt.aprintf` using a template that starts with a literal `{`, which Odin's `fmt`
parses as a brace directive. The oracle itself was correct (`{"v":1,"end":true,"count":7710}`). The test
was wrong, not production code.

Fix in `oracle_test.odin` only: both templates now escape braces as `{{` and `}}` (line 61 terminal row,
line 120 canonical row builder, which had the same latent defect and would have failed next). Production
code, Lean, Quint and `check.py` are unchanged; the oracle comparison is not weakened.

Not re-run: the worker shell requires approval for `mise exec -- python -B atlas/check.py`. The
coordinator must rerun it. Unverified: that `{{`/`}}` yields the exact bytes (inferred from the vendored
Raven Odin sources, which use the same escape); the oracle comparison results themselves, since they never
ran; unit-speed, replay, mutation controls and the later gates. The `-vet` warning at `atlas_test.odin:974`
(`init(&p, &r)` stack reference) is non-fatal in this run and was left as is.

## Retry 6: replay map literal (decision record)

Log `.raven/atlas-check.log` (evidence `.raven/atlas.9n_grhoc`) passed through `unit-none` and failed at `replay-build-none`: `atlas/replay/main.odin:421` used a map literal for `actions`, and Odin dev-2026-12 rejects dynamic literals by default. Fix: `#+feature dynamic-literals` at the top of `atlas/replay/main.odin`. The map allocates from the tracking allocator and is already freed by `delete(model.actions)`, so the leak check still holds. Nothing else changed.

Not re-run: the worker shell requires approval for `odin check` and `check.py`. The coordinator must rerun `mise exec -- python -B atlas/check.py`. Gates after `replay-build-none` (replay runs, unit-speed, mutation controls) have still never executed.

## Retry 7: replay closure gate repaired (decision record)

Log `.raven/atlas-check.log` (evidence `.raven/atlas.ng1oly88`) passed through `replay-build-none` compilation, then failed the closure gate: `replay-none: test files in closure: ['vendor/raven/quint-odin/driver_test.odin', 'vendor/raven/quint-odin/itf_test.odin']`. Cause: `odin build -export-dependencies` lists `*_test.odin` files beside every imported package, as already known for `gpu` and `metal`. The replay binary imports the vendored `quint-odin`, so its test files were listed but never compiled. The check was wrong, not the replay.

Fix in `check.py` only (`check_closure`): the allowlist of dependency packages whose listed test files are tolerated now also contains `vendor/raven/quint-odin`. Test files of the built packages (`atlas`, `atlas/consumer`, `atlas/replay`) still fail a non-test closure. The directory-set comparison against `CLOSURES` is unchanged. Production code, Lean, Quint and replay are untouched.

Not re-run: the worker shell requires approval for `mise exec -- python -B atlas/check.py`. The coordinator must rerun it and read `.raven/atlas-check.log`. Gates after `replay-build-none` (directed and random ITF replay, unit-speed, mutation controls) have still never executed and may surface further items.

## Retry 8: omit-restore mutation control repaired (decision record)

Log `.raven/atlas-check.log` (evidence `.raven/atlas.2bbg78y2`) passed every gate through the
baselines and the first seven mutation controls, then failed with
`control omit-restore: the mutant did not reach the test summary`. Cause: the mutant replaced
`if run.bound_sc != full {` with `if false {`, which leaves the local `full` (atlas.odin:689) unused,
and `-vet` rejects it (`'full' declared but not used`, `logs/077-control-omit-restore-mutant.log`).
The mutation edit was wrong, not production code; the baseline for the same test passed.

Fix in `check.py` only: the mutant is now `if run.bound_sc != full && false {`. It keeps `full`
referenced and still never restores the scissor, so `pixels_quad_after_narrow` must fail on a
`pixel (` diagnostic. Production, tests, Lean, Quint and replay are unchanged. The other mutant edits
were read for the same hazard (unused local after the edit): none drops the last use of an identifier.

Not re-run: the worker shell requires approval for `mise exec -- python -B atlas/check.py`.
The coordinator must rerun it and read `.raven/atlas-check.log`. Controls after `omit-restore`
(`shader-origin`, `blend-dest`, the independent controls, `init-temp-release`) and the `unit-speed`
gate have not yet executed in any run.

## Retry pass (review blockers B1-B5)

All unverified until `mise exec -- python3 -B atlas/check.py` runs:

- B1: `preflight` rejects negative slice lengths as `.Bad_Input`.
- B2: `Atlas.lean` gained theorems for runs, uniform shortcut, flatten indices, binding cache, stats,
  no premature split and upload endpoint equivalence. `plan`, `statsOf` and `emitChunk` were redefined
  structurally (semantics unchanged; `AtlasDriver.lean` uses only `plan`/`statsOf`). The previous file
  is `.raven/Atlas.lean.before-b2`. Tactics may need repair on first run.
- B3: `atlas/interleave` renders quad, atlas, path, text, atlas, quad on one pass (no window) against an
  exact pixel model, plus a viewport+scissor callback test with and without `gpu.restore_full`. It is the
  only atlas package allowed to import `paths` and `text`; `check.py` builds it in both modes and checks
  closure, `deps.py`, `otool` (AppKit forbidden, CoreText allowed) and `INTERLEAVE ok=1 outstanding=0 code=0`.
- B4: consumer reads a Private target through a blit. `review_test.odin` adds malformed slice headers,
  preflight target variants (sampleCount, array, memoryless, view aliasing, foreign target via the
  test-only `target_tag` hook), rectangular subrect upload, partial replace after completion and 1x/2x
  translucent batched-vs-single parity. `gen_cases` gained 10 upload and 5 draw precedence rows.
  Oracle and independent tests verify captured `.Record` fields and real texture pointers. Replay prints
  `REPLAY_DEVICES physical=N mode=simulated` and `check.py` records it in `manifest.json`; physical
  two-device execution is NOT implemented (tags stay simulated). Replay also cross-checks live texture
  width/height (N5).
- B5: API signatures and status headers corrected.
- Not addressed: N1, N2, N3, N4.

## Retry pass 2 (verify failure `interleave-none` and B4.1)

Log `.raven/atlas-check.log` (evidence `.raven/atlas.gslquuqs`) failed at `interleave-none`:
`odin build` lists `*_test.odin` files beside every imported dependency package, and the
interleave closure now includes `paths/` and `text/`. `check_closure` tolerates test files only
in `gpu`, `metal`, `paths`, `text` and `vendor/raven/quint-odin`; `atlas/` test files must still never
appear, and the exact directory-set comparison still rejects any unexpected import (`window` etc.).

B4.1 finished: `rig_test.odin` now uses a Private render target and `read_tex` is a test-owned
blit into a CPU-visible buffer, committed and awaited by the harness (no `getBytes` remains in atlas).

Unverified: this worker's shell denied `odin`, `mise` and `python3`, so nothing from this pass ran.
The coordinator must run `mise exec -- python3 -B atlas/check.py`. Remaining known gaps: N1-N4,
physical two-device coverage (reported as `mode=simulated`).
