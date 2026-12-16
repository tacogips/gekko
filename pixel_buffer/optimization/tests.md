# Bounded Linear Staging Optimization — Independent Tests & Verification Gate

## Overview

Implemented the fail-closed verification gate (`pixel_buffer/optimization/check.py`), its modular stage verifiers (`check_*.py`), and 30 verdict-parser negative unit tests (`test_*.py`) strictly under `pixel_buffer/optimization/`, adhering to [design.md](design.md), [design-review.md](design-review.md), and [.riela/workflows/import-optimization/README.md](../../.riela/workflows/import-optimization/README.md). No production code or files outside `pixel_buffer/optimization/` were modified.

Only the `verify` node runs the full end-to-end gate; all modules, negative controls, and mutation discriminators were verified via targeted foreground checks with private `scripts/odin_paths.py` scratch directories and complete logs under `.raven/test-node-logs/`.

---

## Verification Gate & Test Modules

| File | Responsibility |
|---|---|
| [check.py](check.py) | Top-level foreground entry point. Validates `RIELA_VIDEO_EVIDENCE` (existing, empty, non-symlink absolute path strictly under `.raven/`), resolves `scripts/odin_paths.py` into a private `run.XXXXXXXX` scratch dir (`TMPDIR`/`TMP`/`TEMP`, `MISE_JOBS=1`, `MISE_OFFLINE=1`), records tool/host versions and pre/post SHA-256 source digests (failing if any source changed), executes all 10 required stages, and atomically publishes `manifest.partial` → `manifest.json` (`complete: true`, `failures: []`, `skipped: []`, exact 10 distinct nonempty relative non-symlink unique-inode logs). |
| [check_common.py](check_common.py) | Shared constants (`STAGES`, 8-library `otool -L` allowlist, `LOCAL_VET_PACKAGES`, `OPT_PRIVATE_NAMES`), process-group foreground runner (`run`/`run_ex`) with timeout kill and structured argv/cwd/exit/duration logging, Metal `MTLDebug*` validation evidence auditor, and tool/host version recorder. |
| [check_vectors.py](check_vectors.py) | **`lean` & `vectors` stages:** Verifies Lean `4.36.0`, comment-stripped unsafe-construct scan (`sorry`/`admit`/`axiom`/`native_decide`), `.raven/raven lean prove Staging.lean`, `lean -DwarningAsError=true -o Staging.olean`, and explicit `#print axioms` audit over all 10 named theorems under `Gekko.PixelBuffer.Optimization`. Generates 7,493 deduplicated canonical TSV keys (`6,336` `P` + `1,157` `S`, seed `20261216`) covering `capacity ∈ {0, 1, 2, 3, 17}`, ops `0..8`, MRU/LRU tie-breaks, `U64` saturation, 2-victim `64 MiB` eviction, `80 MiB` oversize release, and out-of-domain no-ops; verifies `lean --run == vectors-debug == vectors-speed == Python big-int oracle`, outcome/mask coverage, and 5 malformed-input decode controls (exit `3`). |
| [check_traces.py](check_traces.py) | **`quint` & `replay` stages:** Verifies `staging.qnt` directed inventory, runs `.raven/raven quint check`, 8 named directed witnesses (`quint test --backend rust --seed 41`) and 200 seeded random traces (`seeds 41, 73`, `100` traces × `60` steps each via `quint run --backend rust`) using relative `--out-itf` templates from trace `cwd`. Strictly validates every ITF JSON (rejecting duplicate keys, `NaN`/`Infinity`, non-canonical `#bigint`, bad `#meta.status`, wrong step count). Replays all traces in `debug` and `speed` (`debug == speed`, `leaks=0 bad_frees=0`, all 20 required edges nonzero), and runs 5 strict-decoder/falsification negative controls + `.raven/raven quint shrink` on both binaries. |
| [check_native.py](check_native.py) | **`debug`, `speed`, `deps`, & `native` stages:** Static build-tag/test-declaration/non-test-import audit; `odin test` (`pixel_buffer/decisions` = 25 tests, `pixel_buffer` = 28 tests) in `debug` and `speed` with `-vet -strict-style -warnings-as-errors`, `MTL_DEBUG_LAYER=1`, `ODIN_TEST_TRACK_MEMORY=true`. Exact `deps.py` closure verification across all 9 parent + optimization targets, `otool -L` allowlist & headless `libSystem.B.dylib`-only checks, caller native-import audit, positive + 30 negative visibility probes on all top-level `@(private)` declarations, and 4 `-define:PIXEL_BUFFER_COUNTERS=false` telemetry-off builds (including executing `probe` under `MTL_DEBUG_LAYER=1`). Runs `optimization/consumer` (`debug` & `speed`, 20/20 cases, `MTLDebugDevice`/`MTLDebugCommandBuffer`, memory drop after 64 MiB destroy) and invokes nested `pixel_buffer/region/check.py` into fresh `<evidence>/region-evidence` with strict `manifest.json` and 10-log validation. |
| [check_mutations.py](check_mutations.py) | **`mutations` stage:** Runs `unittest discover` over all `test_*.py`, verifies parent `pool.odin` mutation anchors remain unique (`count == 1`), and executes all 6 optimization mutation controls in fresh private source copies under `evidence/mutations-work/`, each running **Pristine → Mutated → Restored** with recorded SHA-256 digests and exact predicted failure diagnostics. |
| [check_benchmark.py](check_benchmark.py) | **`benchmark` stage:** Runs timing (`COUNTERS=false`, `TRACK_MEMORY=false`, `OPT_BENCH=true`, `-vet-packages:<LOCAL>`) and accounting (`COUNTERS=true`, `TRACK_MEMORY=true`, `OPT_BENCH=true`, full `-vet`) builds of `test_benchmark_optimization` under `MTL_DEBUG_LAYER=0`. Cross-checks raw `OPT_FRAME` records against `OPT_ROUND` and `OPT_SUMMARY` percentiles/IQR, verifies alternating round execution order across all 15 arms and 4 lifecycle windows, validates zero transient Odin allocations and exact accounting/teardown balance, enforces all quantitative speedup and Direct non-regression gates without lowering thresholds, and emits `VERDICT=INCONCLUSIVE_NOISY` (still failing non-zero) on high-dispersion (`IQR/median > 0.50`) or high-load gate misses. |
| [test_check.py](test_check.py), [test_vectors.py](test_vectors.py), [test_traces.py](test_traces.py), [test_native.py](test_native.py), [test_mutations.py](test_mutations.py), [test_benchmark.py](test_benchmark.py) | 30 negative unit tests covering invalid evidence dirs, non-atomic/empty/duplicate/symlink/escaping stage logs, invalid nested region manifests, timeouts/exit codes, Lean axiom/comment/theorem audits, vector parser/oracle/comparator errors, Quint/ITF/replay strict rejection, Metal validation & `otool -L` allowlist rejections (including strict import-only `probe` `command_class=none` vs draw-consumer separation), all 6 mutation verdict auditors (rejecting wrong line span, step, field, pixel, or surviving mutants) plus `_run_lean_mutation` `cwd=ROOT` and isolated-copy axiom-audit path enforcement, and benchmark regression vs `VERDICT=INCONCLUSIVE_NOISY` handling. |

---

## Defects Caught and Fixed During Independent Testing

1. **Multi-line `#+build darwin` header (`check_native.py`):** `pixel_buffer/optimization_test.odin` begins with `#+test` on line 1 and `#+build darwin` on line 2. Changed `static_audit` from `startswith("#+build darwin\n")` to line-anchored regex matching `^#\+build darwin\s*$`.
2. **Lean comment false positive (`check_vectors.py`):** `Staging.lean`'s header doc comment mentions `zero sorry, admit, axiom, or native_decide`. Added `strip_lean_comments` (handling nested `/- ... -/` block comments and `--` line comments) before scanning code for forbidden tokens, and added a unit test verifying comments are stripped while code occurrences are still rejected.
3. **`quint-odin` out-of-range diagnostic wording (`check_traces.py`):** Out-of-range `#bigint` (`-1` and `2^64` for unsigned `st.idle_bytes`) reports `detail: state: Overflow: idle_bytes/<val>` under `kind DECODE`. Tightened control 5 to assert `kind DECODE`, `idle_bytes`, `Overflow`, and the exact offending value.
4. **macOS APFS case-insensitive directory collision (`check_native.py`):** `OPT_PRIVATE_NAMES` contains both `OPT_BENCH` and `opt_bench`, causing `neg-OPT_BENCH` and `neg-opt_bench` to collide with `FileExistsError` on case-insensitive APFS. Indexed probe directories as `neg-{idx:02d}-{sym}`.
5. **`probe` command class evidence (`check_common.py`, `check_native.py`):** `pixel_buffer/probe` does not allocate a command buffer and emits `VALIDATION device_class=MTLDebugDevice command_class=none`. Added `require_cmd=True` (default) to `check_validation_output` and passed `require_cmd=False` for `probe-nocnt` while still strictly requiring `MTLDebugDevice` and zero validation diagnostics.
6. **Lean mutation working directory for Raven axiom audit (`check_mutations.py`, `test_mutations.py`, commit `28bc532`):** `.raven/raven lean prove` invokes `lean-odin/audit_axioms.py` relative to `cwd`. Running `_run_lean_mutation` with `cwd=tree` (`<evidence>/mutations-work/m1-lean-align`) caused the `pristine` phase to exit `2` in `.raven/import-optimization._q2n9e49/mutations.log`. Fixed `_run_lean_mutation` to run with `cwd=ROOT` while proving and auditing the isolated `Staging.lean` copy at absolute path `src`, required `axiom audit ok: <src> (` on `pristine`/`restored`, and added `test_run_lean_mutation_uses_repo_root_and_audits_isolated_copy` to lock in the invariant.

---

## Targeted Verification Evidence

All commands executed in foreground with private `scripts/odin_paths.py` scratch directories; complete logs are preserved under `.raven/test-node-logs/`:

- **Verdict-parser negative unit tests (`test_*.py`), `odin test` parser, & version probes:**
  - Command: `python3 -B -m unittest discover -s pixel_buffer/optimization -p 'test_*.py' -v` + `audit_odin_test_output` + `record_versions`
  - Result: **exit 0** — `Ran 28 tests in 1.518s — OK`; `decisions=25`, `pixel_buffer=28`; all 8 host/tool version keys recorded (`dev-2026-12`, Lean `4.36.0`, Quint `0.35.0`).
  - Log: `.raven/test-node-logs/unittest-final.log`, `.raven/test-node-logs/versions-check.log`
- **Smoke benchmark & consumer verdict parsers on real hardware logs:**
  - Command: `static_audit()`, `audit_consumer_output()` on `opt-consumer-{debug,speed}.log`, `parse_and_verify_run()` on `optbench-{timing,acct}-smoke.log`
  - Result: **exit 0** — `VERDICT=PASS` (1080p forced Copy smoke `import_ratio=0.2331`, `total_ratio=0.4280`, 2/2 round wins across all Copy pairs; 100% `OPT_FRAME` vs `OPT_ROUND`/`OPT_SUMMARY` percentile agreement; accounting build zero leaks/transient allocations).
  - Log: `.raven/test-node-logs/smoke-parsers.log`
- **Lean 4 proof/axiom audit & 7,493-row differential vectors (`Lean == debug == speed == Python oracle`):**
  - `proofs` (`raven lean prove` 114.5s + `lean -DwarningAsError=true -o Staging.olean` 37.3s + `#print axioms` 0.38s): all 10 named theorems use only `propext`/`Classical.choice`/`Quot.sound`.
  - `run_vectors` (`6,336` `P` + `1,157` `S` = `7,493` unique rows, seed `20261216`, + 5 decode controls on both `debug` and `speed`): **exit 0** in `35.33s`, 0 differences.
  - Logs: `.raven/test-node-logs/vec-check/vectors/lean.log`, `.raven/test-node-logs/vec-check/vectors/vectors.log`, `.raven/test-node-logs/vec-run.log`
- **Quint model check, 208 ITF traces, strict replay (`debug == speed`), 5 negative controls, & `raven quint shrink`:**
  - `generate_traces`: `raven quint check` + 8 directed witnesses (`90` steps) + 200 seeded random traces (`seeds 41, 73`, `12,000` steps) all passed strict ITF audit.
  - `run_replay`: **exit 0** in `27.99s` (`debug == speed`, `leaks=0 bad_frees=0`, all 20 required directed edges & 17 random edges nonzero; all 5 negative controls — falsified `st.idle_bytes` + `raven quint shrink` to 6 states, extra field `act/extra`, empty trace `BAD_TRACE`, init-only zero transitions, and `-1` / `2^64` `Overflow` — passed on both `debug` and `speed`).
  - Logs: `.raven/test-node-logs/trace-check/traces/quint.log`, `.raven/test-node-logs/trace-check/traces/replay.log`, `.raven/test-node-logs/replay-recheck.log`
- **Dependency closures, `otool -L`, 30 visibility probes, telemetry-off builds, & Lean Mutation 1:**
  - `check_deps`: **exit 0** in `37.39s` — all 9 `deps.py` closures exact, `otool -L` headless (`libSystem.B.dylib` only) & 8-library native allowlist verified, positive + all 30 negative `@(private)` probes rejected naming each symbol, all 4 `-define:PIXEL_BUFFER_COUNTERS=false` builds & `probe-nocnt` (`MTLDebugDevice`, `PROBE ok=true cache_made=0`) passed.
  - Mutation 1 (`Staging.lean` `alignPitch` drop `+ align - 1`): **exit 1** as predicted in `24.83s`, Lean error at `(226, 113)` strictly inside `theorem plan_linear_bounds` span `(197, 243)`.
  - Logs: `.raven/test-node-logs/deps-check/deps/deps.log`, `.raven/test-node-logs/deps-check/m1-lean-mut.log`, `.raven/test-node-logs/deps-and-lean-mut.log`
- **Mutations 2–6 (Pristine → Mutated → Restored with SHA-256 verification):**
  - Parent `pool.odin` anchors unique (`count == 1`).
  - Mutation 2 (`vector_contiguous`): caught exact `P key=[7, 5, 32, 1, 16, ...]` `out_col=6: oracle=0 != mutant=1`.
  - Mutation 3 (`replay_in_use_hit`): caught `step 3 action acquire kind STATE_MISMATCH` (`prep.mode: Alloc_Empty vs Hit`, `prep.index: 1 vs 0`).
  - Mutation 4 (`native_stale_pixels`): caught `MISMATCH case=reused_changed_pixels (0,0) got=[26,48,70,255] want=[49,89,129,255]`.
  - Mutation 5 (`native_padded_stride`): caught `MISMATCH case=padded_exact_span_7x5 (0,1) got=[143,237,111,255] want=[106,224,20,255]`.
  - Mutation 6 (`native_teardown_leak`): caught `CASE teardown_accounting FAIL` with `staging_alloc > staging_release`.
  - Result: **exit 0** in `107.49s` (all pristine and restored controls passed with matching SHA-256 digests).
  - Logs: `.raven/test-node-logs/mut-check/mut-odin.log`, `.raven/test-node-logs/mut-odin.log`

- **Post-fix retry checks (after commit `532982d` fixed `benchmark_test.odin` under `COUNTERS=false` and tightened `audit_probe_output`):**
  - **Verdict-parser unit tests (`test_*.py`):** `Ran 29 tests in 2.319s — OK`, exit `0` (`.raven/test-node-logs/recheck-unittest.log`).
  - **Parent `pixel_buffer/consumer` (`-o:speed`, `MTL_DEBUG_LAYER=1`):** `CONSUMER cases=49 passed=49 failed=0 leaks=0`, `MTLDebugDevice`/`MTLDebugCommandBuffer`, balanced counters (`upload=9/9`, `input=88/88`, `wrapper=79/79`, `command=85/85`), exit `0` (`.raven/test-node-logs/recheck-parent-consumer-build.log`, `.raven/test-node-logs/recheck-parent-consumer.log`).
  - **`static_audit()` + telemetry-off `probe-nocnt` (`audit_probe_output` + `otool -L`, `MTL_DEBUG_LAYER=1`):** `STATIC_AUDIT_AND_PROBE_NOCNT=OK`, exit `0` (`.raven/test-node-logs/recheck-probe-and-static.log`, `.raven/test-node-logs/probe-nocnt-run.log`).
  - **Full 5-round × 120-frame `check_benchmark` stage (`accounting=False` + `accounting=True`, `MTL_DEBUG_LAYER=0`):**
    - Run 1 under heavy host contention (`loadavg = 59.31 -> 56.25`): all 6 Copy groups passed (`5/5` wins, `import_ratio = 0.225–0.350`, `total_ratio = 0.381–0.507`), while `direct_1080p` total median missed its 1.10× limit by 13 µs (`1218.7 µs` vs `1205.5 µs` limit); `check_benchmark.py` failed closed with exit `1` and `VERDICT=INCONCLUSIVE_NOISY` (`.raven/test-node-logs/bench-recheck.log`, `.raven/test-node-logs/bench-recheck/benchmark/benchmark.log`).
    - Run 2 (`loadavg = 50.06 -> 54.53`, 1m53s): **exit `0`**, `VERDICT=PASS` across both timing (`COUNTERS=false`, `TRACK_MEMORY=false`) and accounting (`COUNTERS=true`, `TRACK_MEMORY=true`) runs — `direct_1080p` neutral (`import 22.6 µs` vs `21.5 µs`, `total 986.8 µs` vs `990.0 µs`, Direct faster than Copy `5/5`), `forced_copy_1080p` `import_ratio=0.2809` / `total_ratio=0.4871` (`5/5`), `nonsurface_tight_1080p` `0.2794` / `0.4905` (`5/5`), `nonsurface_padded_1080p` `0.2587` / `0.4611` (`5/5`), `nonsurface_tight_1024` `0.1895` / `0.4220` (`5/5`), `depth3_1080p` `0.3522` / `0.3234` (`5/5`), `load_1080p` `0.2385` / `0.4260` (`5/5`), zero transient Odin allocations and balanced teardown counters (`.raven/test-node-logs/bench-recheck-2.log`, `.raven/test-node-logs/bench-recheck-2/benchmark/benchmark.log`).

- **Post-fix retry checks (after commit `28bc532` fixed `_run_lean_mutation` `cwd=ROOT` and isolated-path audit):**
  - **Verdict-parser unit tests (`test_*.py`):** `Ran 30 tests in 1.003s — OK`, exit `0` (`.raven/test-node-logs/recheck-unittest-30.log`).
  - **Parent, region, and optimization mutation anchors + static audit:** All 13 parent `pixel_buffer/check.py` anchors (`11` decision + `2` native), both optimization parent anchors, and all 6 optimization mutation anchors verified unique (`count == 1`); `static_audit()` passed (`sources_tracked=67`), exit `0` (`.raven/test-node-logs/recheck-anchors-and-static.log`).
  - **Real Lean mutation control (`_run_lean_mutation`, `pristine → mutated → restored`):** Verified on `HEAD` (`28bc532`) with `.raven/raven` + Lean `4.36.0`: `pristine` exit `0` (`axiom audit ok` on isolated `m1-lean-align/Staging.lean`), `mutated` exit `1` (`Staging.lean:226:113` inside `plan_linear_bounds` span `(197, 243)`), `restored` exit `0` (matching SHA-256) (`.raven/implement-logs/recheck-lean-mutation.log`, `.raven/implement-logs/lean-mut-recheck.LHnizbbx/lean-mut.log`).
  - **Prior verify stages 1–5 on unchanged production/test sources (`.raven/import-optimization._q2n9e49/`):** `check_vectors` (`lean`, `vectors`), `check_traces` (`quint`, `replay`), `check_packages` (`debug`, `speed`), `check_native` (`native` + nested `region-evidence/manifest.json` `complete: true`), and `check_deps` (`deps`) all passed prior to the `m1-lean-align` `cwd` defect fixed in `28bc532`.

---

## Handoff to Verify Node

Ready for the `verify` node to execute the full verification gate:
1. `mise run build:raven`
2. Create fresh empty absolute `RIELA_VIDEO_EVIDENCE` under `.raven/` and run `mise exec -- python -B pixel_buffer/optimization/check.py` (executes all 10 stages including nested `pixel_buffer/region/check.py`, all 6 full Pristine→Mutated→Restored controls, full 5-round × 120-frame timing + accounting benchmarks, and atomic `manifest.json` publication).
3. Run existing `mise run verify:pixel-buffer` regression.
