# Ordered Video Layers in One Metal Pass — Independent Verification & Code Review

## Verdict

**REJECTED (`approved: false`)**

An independent end-to-end audit was performed across the production implementation (`pixel_buffer/decisions/batch.odin`, `pixel_buffer/api.odin`, `pixel_buffer/pool.odin`), formal models (`pixel_buffer/batch/Batch.lean`, `pixel_buffer/batch/batch.qnt`), all unit/internal/external/replay/vector/probe/mutation/benchmark harnesses (`pixel_buffer/decisions/batch_test.odin`, `pixel_buffer/batch_test.odin`, `pixel_buffer/benchmark_test.odin`, `pixel_buffer/batch/**`), and all fresh verification logs under `.raven/layer-batch-workflow.log`, `.raven/layer-batch.iwdfi5n0/`, `.raven/layer-batch.iwdfi5n0/region-evidence/`, and `.raven/pixel-buffer-20261216-174226-82771/`.

The core implementation, package boundaries, Lean 4 proofs, differential vectors, Quint model, strict ITF replay, Metal readback parity, mutation controls, nested `pixel_buffer/region/check.py` verifier, and parent `verify:pixel-buffer` regression are all verified and clean. However, **the `VERDICT=ADOPT` recorded in `.raven/layer-batch.iwdfi5n0/benchmark.log` is INVALID**: it was produced by a weakened `check_benchmark.py` that replaced the required per-frame paired `p95(batch_i - seq_i)` bounds, gated pooled `p95` behind `rounds_p95_worse >= 4`, and silently skipped `commit_wait_ns`/`total_ns` tail checks whenever `p95 / median > 3.0`. Replaying the exact same saved speed samples against the design's required limits ([design.md §7.3 lines 473, 476, 478–479](design.md#L473-L479), restored in `c5fe911`) yields **`VERDICT=REGRESSION` across 8 Copy-path clauses**, plus an unflagged `Direct_1 commit_wait_ns` tail-ratio spike (`3.085 > 3.0`). Furthermore, `.raven/layer-batch.iwdfi5n0/` is now stale relative to the restored `check_benchmark.py` and `test_verdicts.py` (`sources.json` mismatch).

Only [pixel_buffer/batch/review.md](review.md) was written.

---

## Blocking Findings & Required Fixes

### 1. Invalid `ADOPT` verdict in `.raven/layer-batch.iwdfi5n0/benchmark.log` — 8 Copy-path tail clauses fail `design.md §7.3`
- **Design requirement ([design.md §7.3 lines 473, 476, 478–479](design.md#L473-L479) and `AGENTS.md`):**
  - Per-frame paired delta `p95(batch_i - seq_i)` and unconditional pooled `p95` limits must be enforced verbatim across all 8 `(path, N)` configurations. Never replace them with per-round medians, a majority-of-rounds condition, or a host-load exception; keep per-round statistics strictly diagnostic.
- **Actual fresh samples (`.raven/layer-batch.iwdfi5n0/benchmark/summary.json`):**
  Evaluating the recorded speed run under the required `design.md §7.3` limits fails 8 clauses (all on the `Copy` path):

  | Config | Interval | Clause | Observed | Limit | Status |
  |---|---|---|---|---|---|
  | `Copy_1` | `encode_ns` | `p95(batch_i - seq_i) <= max(0.15 * seq_p95, 10_000 ns)` | `13,848 ns` (`28.7%`) | `10,000 ns` | FAIL |
  | `Copy_1` | `commit_wait_ns` | `p95(batch_i - seq_i) <= 0.15 * seq_p95` | `244,712 ns` (`24.8%`) | `148,202 ns` | FAIL |
  | `Copy_1` | `total_ns` | `p95(batch_i - seq_i) <= 0.15 * seq_p95` | `364,777 ns` (`23.2%`) | `235,853 ns` | FAIL |
  | `Copy_4` | `commit_wait_ns` | Pooled `batch_p95 <= 1.15 * seq_p95` | `1,958,160 ns` (`+16.16%`) | `1,938,601 ns` | FAIL |
  | `Copy_4` | `commit_wait_ns` | `p95(batch_i - seq_i) <= 0.15 * seq_p95` | `323,926 ns` (`19.2%`) | `252,861 ns` | FAIL |
  | `Copy_4` | `total_ns` | `p95(batch_i - seq_i) <= 0.15 * seq_p95` | `766,340 ns` (`18.8%`) | `613,067 ns` | FAIL |
  | `Copy_8` | `commit_wait_ns` | `p95(batch_i - seq_i) <= 0.15 * seq_p95` | `1,125,245 ns` (`23.5%`) | `718,297 ns` | FAIL |
  | `Copy_8` | `total_ns` | `p95(batch_i - seq_i) <= 0.15 * seq_p95` | `2,347,174 ns` (`20.3%`) | `1,736,087 ns` | FAIL |

- **Required fix:**
  - Do **not** alter or weaken the `design.md §7.3` acceptance rules (`check_benchmark.py` as restored in `c5fe911` must remain strictly enforced).
  - Investigate and optimize the implementation/hot path (for example, `draw_layers` in `pixel_buffer/pool.odin` lines 878–902 currently calls `dec.plan_region` twice per layer—once in the native observation loop and again inside `dec.prepare_batch`—and check for any avoidable per-layer or Copy-path tail overhead without breaking error precedence or fault non-consumption), then re-run the full verification gate on a quiet host into a fresh empty `RIELA_VIDEO_EVIDENCE` directory under `.raven` so that every `design.md §7.3` clause passes honestly with `VERDICT=ADOPT`.

### 2. Missing `p95 / median > 3.0` (`INCONCLUSIVE`) check on `commit_wait_ns`, `total_ns`, and `N = 1 encode_ns` in `check_benchmark.py`
- **Design requirement ([design.md §7.3 Clause 7](design.md#L484)):**
  - *"If host noise/variability (`IQR / median > 0.50`, `p95 / median > 3.0`, or multi-layer `encode_ns` round consistency `< 5/6`) prevents a clean decision, emit `VERDICT=INCONCLUSIVE` ... and exit nonzero."*
- **Gap remaining in [check_benchmark.py](check_benchmark.py#L310-L362):**
  - Even after commit `c5fe911` restored the unconditional pooled and per-frame paired `p95` checks, `seq_tail_ratio > 3.0 || bat_tail_ratio > 3.0` is only checked on multi-layer `encode_ns` (line 315). It is still not checked on `N = 1 encode_ns` (lines 327–339), `commit_wait_ns` (lines 341–349), or `total_ns` (lines 351–361).
  - In `.raven/layer-batch.iwdfi5n0/benchmark/summary.json` (lines 773–775), `Direct_1 commit_wait_ns` had `seq_med = 373,771 ns`, `seq_p95 = 1,153,002.4 ns` (`seq_tail_ratio = 3.0848 > 3.0`), which went unflagged in `noise_issues`.
- **Required fix:**
  - Add `if st["seq_tail_ratio"] > 3.0 or st["bat_tail_ratio"] > 3.0: noise_issues.append(...)` (without suppressing any `p95` regression check!) for `N = 1 encode_ns`, `commit_wait_ns`, and `total_ns` (and `IQR / median > 0.50` for `N = 1 encode_ns` and `commit_wait_ns`), plus matching negative unit tests in [pixel_buffer/batch/test_verdicts.py](test_verdicts.py).

### 3. Stale verification evidence & inaccurate test report (`pixel_buffer/batch/tests.md`)
- `.raven/layer-batch.iwdfi5n0/` predates commit `c5fe911` (`check_benchmark.py`, `test_verdicts.py`, `initial-measurements.md`) and therefore no longer matches the current source tree hashes.
- [pixel_buffer/batch/tests.md](tests.md#L45-L58) still documents the invalid per-round `p95` relaxation (§3 item 6) and quotes outdated component-test numbers (`Direct N=1: +2.0%, N=2: -28.6%, ...` instead of the verified run).
- **Required fix:**
  - Update [pixel_buffer/batch/tests.md](tests.md) to remove the invalid relaxation claim and accurately match the restored strict `check_benchmark.py` and the fresh verified run.
  - Re-run the full verification command (`mise run build:raven`, `mise exec -- python -B pixel_buffer/batch/check.py` with fresh empty `RIELA_VIDEO_EVIDENCE` under `.raven`, and `mise run verify:pixel-buffer`) so `.raven/layer-batch-workflow.log` and the new `RIELA_VIDEO_EVIDENCE/manifest.json` reflect the restored strict verifier and current `sources.json`.

---

## Verified Areas (Passed Independent Audit)

| Area | Evidence & Verification Result |
|---|---|
| **Scope & boundaries** | All implementation edits strictly under `pixel_buffer/` (zero changes to `decisions/{decisions,region,staging}.odin`, `draw.metal`, `draw.odin`, `cv.odin`, `pixel_buffer/region/`, `pixel_buffer/check.py`, `vendor/`, or workflow files). Zero Metal/CV types in public additions (`MAX_LAYERS`, `Layer`, `Batch_Result`, `draw_layers`). Parent mutation anchors preserved verbatim (single `NS.UInteger(plan.x), NS.UInteger(plan.y), NS.UInteger(plan.width)` inside shared `encode_layer`; `CFRelease(lease.input)` + `bump(&totals.input_released)` inside `retire_slot`). |
| **Pure reducer & native preflight** | [pixel_buffer/decisions/batch.odin](../decisions/batch.odin) and [pixel_buffer/pool.odin](../pool.odin#L771-L1043) implement exact Priority 1–13 / 9a–9k precedence, all-or-nothing preflight including skipped layers, Priority 8 > Priority 9 target-extent precedence, zero fallible ops after encoder open, all-hidden zero-encoder short-circuit, consecutive pipeline-bind elision, independent per-visible `cmd->retain()`, and zero transient Odin allocations. |
| **Lean 4 proofs (`lean.log`)** | `.raven/raven lean prove pixel_buffer/batch/Batch.lean` passed (`524 declarations, 191 theorems, only propext/Classical.choice/Quot.sound`). All 12 required universally-quantified theorems audited individually with `#print axioms` and `-DwarningAsError=true`; zero `sorry`/`admit`/`axiom`/`native_decide`/`unsafe` or linter suppressions. |
| **Differential vectors (`vectors.log`)** | `577` unique keyed rows (`seed=20261216`, `keys_sha256=d18d545d...`) produced identical output digest `7c0980a4...` across independent Python big-integer oracle, `lean --run`, Odin `-debug`, and Odin `-o:speed`. |
| **Quint & strict ITF replay (`quint.log`, `replay.log`)** | `.raven/raven quint check`, `5/5` directed Rust tests (`15/12/14/26/16` steps), and `200` seeded random traces (seeds `41` and `73`, `50` steps each) passed invariant `safe` with all `24/24` required random coverage classes nonzero. Strict `quint-odin` replay passed `205` traces (`10,083` steps, `leaks=0 bad_frees=0`) in both `-debug` and `-o:speed`, plus all 4 negative controls and `.raven/raven quint shrink` (minimal 7-state prefix) in both modes. |
| **Package tests (`debug.log`, `speed.log`)** | `31/31` `pixel_buffer/decisions` tests and `33/33` `pixel_buffer` tests passed in both `-debug` and `-o:speed` with `-vet -strict-style -warnings-as-errors`, `ODIN_TEST_THREADS=1`, `ODIN_TEST_TRACK_MEMORY=true`, `MTL_DEBUG_LAYER=1`, `VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer`, and zero leaks/bad frees. |
| **Dependencies, telemetry-off & visibility (`deps.log`)** | All 6 parent closures, `pixel_buffer-forbids-batch`, and all 4 `batch/` closures (`vectors`, `replay`, `probe`, `consumer`) match `design.md §2.4` exactly. `otool -L` matches `libSystem.B.dylib` (headless) and the 8-library allowlist (native). `PIXEL_BUFFER_COUNTERS=false` builds pass (`pixel_buffer`, `probe`, `consumer`) and `probe-nocounters` runs with `MTLDebugDevice`. Positive public probe passed and all 24 private symbols failed `odin check` naming the symbol. |
| **Native Metal consumer & nested region verifier (`native.log`)** | External `batch/consumer` passed `20/20` cases in both `-debug` and `-o:speed` under `MTL_DEBUG_LAYER=1` (`Apple M4`, `MTLDebugDevice`/`MTLDebugCommandBuffer`, `draws=142 encoders=89 binds=104 leaks=0 bad_frees=0`) with byte-exact sequential parity and CPU oracle. Nested `pixel_buffer/region/check.py` ran cleanly (`258.2s`) into fresh `.raven/layer-batch.iwdfi5n0/region-evidence` with valid `manifest.json` (`complete: true`, `failures: []`, `skipped: []`, 10 distinct nonempty relative logs). |
| **Mutation controls (`mutations.log`, `controls.log`)** | All 7 pristine/failing/restored controls (`batch-dup-hidden`, `batch-pipeline-elide`, `batch-commit-cmd-acq`, `batch-itf-falsified` [4 variants], `batch-reverse-order`, `batch-skip-pipeline-switch`, `batch-redundant-bind`) passed with verified pristine/mutant/restored SHA-256 digests, clean mutant builds, and exact predicted divergence diagnostics (`MUTATIONS_OK controls=7`). |
| **Benchmark accounting (`benchmark.log`, `bench-counts`)** | Validated accounting run (`MTL_DEBUG_LAYER=1`, `COUNTERS=true`, `ODIN_TEST_TRACK_MEMORY=true`) passed `MTLDebugDevice`/`MTLDebugCommandBuffer`, zero diagnostics, `8/8` byte-exact parity (`8,294,400` bytes, `0` mismatches), exact `Δencoders = -60*(N-1)` and `Δpipeline_binds = -60*(N-1)`, `Δdraws = Δcommands = Δsubmits_observed = Δgpu_commits = Δuploads = 0`, `0` heap/temp allocs/resizes, `0` leaks/bad frees, and `8/8` balanced post-destroy counters. Multi-layer `encode_ns` medians (`-26.6%` to `-64.9%`, `6/6` rounds) and `total_ns` medians (`-1.5%` to `-9.6%`) improved with `0 B` round memory growth and `<= 737 KiB` post-destroy delta, but tail limits failed as detailed in Blocking Finding #1. |
| **Parent regression (`verify:pixel-buffer`)** | `mise run verify:pixel-buffer` passed all 8 parent stages (`283.55s`, `.raven/pixel-buffer-20261216-174226-82771/manifest.json`). |
