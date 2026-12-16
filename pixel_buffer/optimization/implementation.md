# Bounded Linear Staging Optimization — Implementation

## Scope and Architecture Summary

Implemented the approved bounded retirement-gated linear staging optimization for the synchronous Metal Copy import path in `pixel_buffer/`, strictly following [pixel_buffer/optimization/design.md](design.md) and [pixel_buffer/optimization/design-review.md](design-review.md) with zero changes outside `pixel_buffer/` and zero API or Direct-path regressions.

- **Primary Copy path (Apple Silicon unified memory):** Per-pool bounded staging table (`capacity <= 16`, idle byte cap `COPY_IDLE_MAX_BYTES = 64 MiB`) storing write-combined `.Shared` linear `MTLBuffer` backings paired with aligned 2D `BGRA8Unorm` `MTLTexture` views (`offset = 0`, `bytesPerRow = dst_pitch`) uploaded via pitch-aware `copy_rows` (contiguous `mem.copy` only when `src_pitch == row == dst_pitch`, row-by-row copy otherwise, never reading trailing bytes past the final row).
- **Safe fallback Copy path:** Retirement-gated tiled `MTLTexture` (`.Shared` on unified memory, `.Managed` on discrete GPUs) uploaded via `replaceRegion`, automatically selected when unified memory is absent, device linear alignment is invalid/unsupported, aligned buffer length exceeds `maxBufferLength`, or `faults.force_tiled` is set.
- **Direct path & `CVMetalTextureCache` preserved:** `import_direct`, `draw`/`draw_region`/`encode_draw`, `CVMetalTextureCache` creation/flushing semantics, and all parent `pixel_buffer/` and `pixel_buffer/region/` mutation anchors remain intact. Non-IOSurface inputs under `.Direct_Only` continue to return `.Not_Shareable`.

## Implemented Files (Strictly Under `pixel_buffer/`)

| File | Role |
|---|---|
| [pixel_buffer/decisions/staging.odin](../decisions/staging.odin) | Zero-import pure `"contextless"` staging planner (`plan_copy_staging`) and bounded retirement-gated staging state machine (`staging_open`, `staging_prepare`, `staging_evict_for_miss`, `staging_commit`, `staging_abort`, `staging_retire` with bounded `0 ..< st.capacity` eviction loop, `staging_close`, `staging_invariant`). |
| [pixel_buffer/decisions/staging_test.odin](../decisions/staging_test.odin) | Unit and seeded property tests for `staging.odin` (`#+test`, standalone `@(test)` lines). |
| [pixel_buffer/api.odin](../api.odin) | Appended 10 physical staging `u64` fields to `Counters` (compiled out under `PIXEL_BUFFER_COUNTERS=false`), added `@(private) bump_max`, private test seams (`staging_view`, `force_tiled`, `no_staging_reuse`) on `@(private) Fault_Plan`, and zero-import `#config(PIXEL_BUFFER_OPT_BENCH, false)` timing callback hook (`Opt_Bench_Timing`, `opt_bench`, `opt_bench_mark`, `opt_bench_record`). |
| [pixel_buffer/pool.odin](../pool.odin) | Cached immutable device capabilities (`unified`, `linear_align`, `max_buffer_len`) in `init`; embedded inline `Staging_State` and `[MAX_SLOTS]Staging_Res` in `Native` (zero steady-state Odin allocations); zero-safe `Lease.staging_entry_plus1` and `Lease.staging_buf`; exact transactional `import_copy`, `retire_slot`, and `destroy`; `check_copy_texture`, `copy_rows`, `release_staging_res`, `release_staging_mask`, `apply_staging_counters`; root-resource target alias check in `observe_draw`. |
| [pixel_buffer/optimization_test.odin](../optimization_test.odin) | Same-package Darwin `#+test` suite covering changed pixels, multi-in-flight reverse retirement, alternating sizes & LRU eviction, exact-span linear vs padded tiled fallback, 64 MiB idle cap & 80 MiB oversize immediate release, cold/post-evict/warm fault injection rollback, exhaustion/discard/cancel/destroy/reinit, non-pointer caching, zero transient Odin allocations, and Direct/target-alias isolation. |
| [pixel_buffer/benchmark_test.odin](../benchmark_test.odin) | Preserved `test_benchmark_direct_vs_copy` and `test_benchmark_region` untouched; added `test_benchmark_optimization` guarded by `OPT_BENCH` with address-safe scratch-pool parity (`bench_frame_on`), isolated per-arm pools, raw per-frame `OPT_FRAME` logs (`phase=cold` and `phase=steady`), per-round/pooled median/p95/IQR summaries, high-water/teardown accounting, paired Direct/Copy/depth-3 arms, and deterministic concurrent CPU load workers (`core:thread` + `core:sync/atomic`, `-vet`-clean when `OPT_BENCH=false`). |
| [pixel_buffer/optimization/Staging.lean](Staging.lean) | Independent Lean 4 mathematical specification, 10 audited theorems (`plan_invalid_none`, `plan_linear_bounds`, `plan_row_safety`, `plan_contiguous_equiv`, `plan_fallback_total`, `prepare_progress`, `step_preserves_well_formed`, `no_live_overwrite_or_evict`, `conservation_and_rollback`, `trace_preservation`), and canonical TSV vector emitter (`lean --run`). |
| [pixel_buffer/optimization/staging.qnt](staging.qnt) | Independent Quint model coupling pool ledger, staging cache with production `COPY_IDLE_MAX_BYTES = 64 MiB` and 6-geometry palette, full-lifetime (`Ready`/`Bound`/`In_Flight`) content-corruption oracle, 8 directed witness tests, and guided random exploration. |
| [pixel_buffer/optimization/vectors/main.odin](vectors/main.odin) | Headless differential TSV vector runner over production `decisions/staging.odin` (`P` and `S` keys). |
| [pixel_buffer/optimization/replay/main.odin](replay/main.odin) | Headless strict ITF replay driver using `vendor/raven/quint-odin` driving production `decisions.{apply, plan_copy_staging, staging_*}`. |
| [pixel_buffer/optimization/consumer/fixture.odin](consumer/fixture.odin) | Darwin CoreVideo/Objective-C synthetic source & validation helper (`make_surface`, exact-span `make_bytes_exact`, `refill_bytes_exact`, `class_name`). |
| [pixel_buffer/optimization/consumer/main.odin](consumer/main.odin) | External public-API Metal acceptance consumer (no Metal/CoreVideo imports; `PIXEL_BUFFER_COUNTERS=false`-clean; tracking allocator `leaks=0 bad_frees=0`; 20 hardware cases including `reused_changed_pixels`, `multi_inflight_reverse_retire`, `alternating_sizes_cap{1,2}`, exact-span `padded_exact_span_*` + `padded_scaled_7x5` + `padded_region_8_orientations`, `oversize_and_idle_cap`, `non_pointer_caching`, `discard_and_cancel_reuse`, `direct_preservation_and_rejections`, `teardown_accounting`, and `reinit_same_address`). |

## Defects Found and Fixed During Implementation

1. **Parity failure & owner-copy leaks in `benchmark_test.odin` (`.raven/implement-logs/test-optbench-acct-smoke.log`):**
   - `opt_verify_parity` previously copied address-bound `gt.Fixture` and `gt.Color` into a `Rig_Bench` value, failing self-address checks and skipping ticket cancellation on error; `Bytes_Backing` heap allocations were also unfreed on success.
   - Fixed via address-preserving `bench_frame_on`, proper deferred `CFRelease` / `delete` / `free` teardown, defensive pool/in-flight-ring/load-worker `defer` cleanup on early return, `defer opt_bench = {}`, and raw per-frame `OPT_FRAME` output (`phase=cold` and `phase=steady`) outside timed sections.
2. **Design-review non-blocking notes addressed:**
   - Bounded `for _ in 0 ..< st.capacity` eviction loop with `break` in `decisions/staging.odin:staging_retire`.
   - `-vet -strict-style -warnings-as-errors` cleanliness in `benchmark_test.odin` when `PIXEL_BUFFER_OPT_BENCH=false` and explicit `opt_bench.alloc_ns = 0; opt_bench.upload_ns = 0` reset before every frame.
   - Standalone `@(test)` lines in all `*_test.odin` files (`declared_tests` counts match executed counts: `pixel_buffer/decisions` = 25, `pixel_buffer` = 28), untagged headless files, and `#+build darwin` on Darwin-only files.
3. **Unused `dec` import in `PIXEL_BUFFER_COUNTERS=false` vetted builds (`benchmark_test.odin`, caught by `verify` in `.raven/import-optimization.tu5vumxn/region-evidence/benchmark/benchmark.log`):**
   - In `pixel_buffer/benchmark_test.odin`, `import dec "decisions"` was only referenced by `dec.COPY_IDLE_MAX_BYTES` inside a `when COUNTERS { ... }` block in `opt_run_group`, causing `Error: 'dec' declared but not used` under `-vet -strict-style -warnings-as-errors -define:PIXEL_BUFFER_COUNTERS=false` (triggered by nested `pixel_buffer/region/check_benchmark.py` and timing-mode `optbench-false`).
   - Because `nat.staging.high_water_entries` and `nat.staging.idle_bytes` are maintained unconditionally (even when `COUNTERS == false`), removed the `when COUNTERS` guard around `testing.expect(t, hw_entries <= u64(cfg.capacity))` and `testing.expect(t, idle_bytes <= dec.COPY_IDLE_MAX_BYTES)` in `opt_run_group`. This both enforces the high-water cap in timing mode and keeps `dec` used across every `#config` combination.
4. **Lean mutation working directory missing `lean-odin/audit_axioms.py` (`check_mutations.py`, caught by `verify` in `.raven/import-optimization._q2n9e49/mutations.log`):**
   - `vendor/raven/cli/lean.odin` invokes `python lean-odin/audit_axioms.py axioms <file>` relative to the process working directory (`AUDIT :: "lean-odin/audit_axioms.py"`). In `pixel_buffer/optimization/check_mutations.py:_run_lean_mutation`, passing `cwd=tree` (`<evidence>/mutations-work/m1-lean-align`) caused the `pristine` phase of `.raven/raven lean prove <src>` to fail with exit `2` (`can't open file '.../m1-lean-align/lean-odin/audit_axioms.py'`).
   - Fixed `_run_lean_mutation` to invoke `.raven/raven lean prove <src>` with `cwd=ROOT` (where `lean-odin -> vendor/raven/lean-odin` exists) while targeting the isolated `Staging.lean` copy at absolute path `src`, and tightened the pristine/restored assertion to require `f"axiom audit ok: {src} (" in out`. Added `test_run_lean_mutation_uses_repo_root_and_audits_isolated_copy` in `pixel_buffer/optimization/test_mutations.py`.

## Targeted Verification Evidence (Pre-Test-Node Handoff)

All commands ran in foreground with private `mktemp -d "$root/run.XXXXXXXX"` scratch directories under `python3 -B scripts/odin_paths.py`, keeping binaries and logs under `.raven/implement-logs/`:

- **Lean 4 proofs & axiom audit:**
  - `lean -DwarningAsError=true pixel_buffer/optimization/Staging.lean` → exit 0 (`.raven/implement-logs/lean-check.log`, zero diagnostics).
  - `.raven/raven lean prove pixel_buffer/optimization/Staging.lean` → exit 0 (`.raven/implement-logs/raven-lean-prove.log`: `axiom audit ok: pixel_buffer/optimization/Staging.lean (1016 declarations, 660 theorems, only propext/Classical.choice/Quot.sound)`).
- **Differential vectors smoke (`Lean == Odin debug == Odin speed`):**
  - Built `pixel_buffer/optimization/vectors` in `debug` and `speed` (`-vet -strict-style -warnings-as-errors`, `otool -L` lists only `/usr/lib/libSystem.B.dylib`).
  - `diff` across `lean --run pixel_buffer/optimization/Staging.lean`, `opt-vectors-debug`, and `opt-vectors-speed` on `P` and `S` smoke keys → 0 differences (9/9 rows identical).
- **Quint typecheck & directed replay:**
  - `.raven/raven quint check pixel_buffer/optimization/staging.qnt` → exit 0.
  - Built `pixel_buffer/optimization/replay` in `debug` and `speed` (`-vet -strict-style -warnings-as-errors`, `otool -L` lists only `/usr/lib/libSystem.B.dylib`).
  - All 8 directed Quint witnesses (`steadyReuseTest`, `multiInFlightReverseRetireTest`, `alternatingSizesEvictionTest`, `oversizeAndMultiVictimCapTest`, `discardAndReadyCancelTest`, `faultAndPostEvictRollbackTest`, `mixedDirectAndCopyTest`, `destroyReinitTest`) passed under `quint test --backend rust --seed 41` and replayed identically through `opt-replay-debug` and `opt-replay-speed` (`.raven/implement-logs/opt-replay-debug.log` == `.raven/implement-logs/opt-replay-speed.log`, exit 0):
    `Replayed 8 traces (pixel-buffer-staging) leaks=0 bad_frees=0`
    `COVERAGE traces=8 steps=90 linear_alloc=17 tiled_alloc=2 reuse_hit=4 miss_evict=2 post_evict_abort_fresh=1 retire_park=22 retire_exact_cap_64mib=1 retire_multi_victim_evict=1 retire_oversize_release=1 retire_budget_evict=2 abort_fresh=2 abort_reuse_access=1 abort_reuse_invalid=1 direct_acquire=1 reordered_complete=4 bound_discard_cancel=1 ready_cancel=12 gpu_error=1 destroy_drain=8 reinit=1` (all 20 required edges nonzero).
- **Unit & native in-package tests (`MTL_DEBUG_LAYER=1`, `ODIN_TEST_TRACK_MEMORY=true`, `-vet -strict-style -warnings-as-errors`):**
  - `pixel_buffer/decisions` debug (`.raven/implement-logs/test-dec-debug.log`): 25/25 PASS in 62.5 ms, 0 leaks.
  - `pixel_buffer/decisions` speed (`.raven/implement-logs/test-dec-speed.log`): 25/25 PASS in 23.6 ms, 0 leaks.
  - `pixel_buffer` debug (`.raven/implement-logs/test-pb-debug-latest.log`): 28/28 PASS in 14.3 s, `MTLDebugDevice`/`MTLDebugCommandBuffer`, 0 leaks, 0 validation diagnostics.
  - `pixel_buffer` speed (`.raven/implement-logs/test-pb-speed.log`): 28/28 PASS in 512.9 ms, `MTLDebugDevice`/`MTLDebugCommandBuffer`, 0 leaks, 0 validation diagnostics.
- **External acceptance consumer (`MTL_DEBUG_LAYER=1`, tracking allocator):**
  - `opt-consumer-debug` (`.raven/implement-logs/opt-consumer-debug.log`): `CONSUMER cases=20 passed=20 failed=0 leaks=0 bad_frees=0`, `MTLDebugDevice`/`MTLDebugCommandBuffer`, 0 validation diagnostics.
  - `opt-consumer-speed` (`.raven/implement-logs/opt-consumer-speed.log`): `CONSUMER cases=20 passed=20 failed=0 leaks=0 bad_frees=0`, `otool -L` exact 8-library allowlist.
- **Dependency closures & telemetry-off builds (`-define:PIXEL_BUFFER_COUNTERS=false -vet -strict-style -warnings-as-errors`):**
  - `deps.py --collection gekko=. --forbid-tests-under .` verified exact closures for `pixel_buffer/decisions`, `pixel_buffer`, `pixel_buffer/optimization/vectors`, `pixel_buffer/optimization/replay`, and `pixel_buffer/optimization/consumer`.
  - Clean telemetry-off builds for `pixel_buffer`, `pixel_buffer/probe` (run under `MTL_DEBUG_LAYER=1`: `PROBE ok=true cache_made=0`), `pixel_buffer/consumer`, and `pixel_buffer/optimization/consumer`.
  - Unique mutation anchors verified (`count == 1`) in `pixel_buffer/pool.odin`, `pixel_buffer/decisions/staging.odin`, and `pixel_buffer/optimization/Staging.lean`.
- **Benchmark smoke (`rounds=2, frames=12, warmup=4`, `MTL_DEBUG_LAYER=0`):**
  - Accounting build (`.raven/implement-logs/optbench-acct-smoke.log`): PASS, 0 leaks, `heap=0 temp=0 resizes=0`, `OPT_FRAME_COUNT=379`, balanced teardown counters and `gt.memory` release on all candidate arms.
  - Timing build (`COUNTERS=false`, `TRACK_MEMORY=false`, `.raven/implement-logs/optbench-timing-smoke.log`): PASS in 1.60 s, `OPT_FRAME_COUNT=379`. Smoke 1080p Copy import medians dropped from `2.19–2.25 ms` (baseline) to `0.51–0.55 ms` (candidate, ~75–77% reduction), total medians from `3.45–3.63 ms` to `1.48–1.63 ms` (~55–57% reduction), with Direct neutral (`22.1 µs` candidate vs `23.8 µs` baseline).
- **Post-verify retry checks after `benchmark_test.odin` `COUNTERS=false` fix (all foreground, private `scripts/odin_paths.py` scratch):**
  - Nested `pixel_buffer/region/check_benchmark.py` (`accounting=False` + `accounting=True` + 21 negative controls in `region/test_benchmark.py`): **exit 0** (56 s; `.raven/implement-logs/region-bench-recheck.log`, `.raven/implement-logs/region-bench-check/benchmark/benchmark.log`).
  - Vetted compile & execution matrix (`.raven/implement-logs/recheck-matrix.log`, **exit 0**):
    - `optbench` timing smoke (`PIXEL_BUFFER_OPT_BENCH=true`, `COUNTERS=false`, `TRACK_MEMORY=false`, `-vet-packages:<LOCAL>`, `.raven/implement-logs/recheck-optbench-false.log`): PASS (`Finished 1 test in 932.574ms`).
    - `optbench` accounting smoke (`PIXEL_BUFFER_OPT_BENCH=true`, `COUNTERS=true`, `TRACK_MEMORY=true`, full `-vet`, `.raven/implement-logs/recheck-optbench-true.log`): PASS (`Finished 1 test in 567.011ms`).
    - Parent `test_benchmark_direct_vs_copy` smoke (`COUNTERS=false` `-vet-packages:<LOCAL>` and `COUNTERS=true` full `-vet`, `.raven/implement-logs/recheck-parent-bench-{false,true}.log`): PASS.
    - Full `pixel_buffer` test suite in `debug` and `speed` (`MTL_DEBUG_LAYER=1`, `ODIN_TEST_TRACK_MEMORY=true`, full `-vet`, `.raven/implement-logs/recheck-pb-{debug,speed}.log`): 28/28 PASS in both modes with `MTLDebugDevice`/`MTLDebugCommandBuffer` and 0 leaks.
- **Post-verify retry checks after `check_mutations.py` Lean `cwd=ROOT` fix (foreground, private `scripts/odin_paths.py` scratch):**
  - Verdict-parser & mutation unit tests (`mise exec -- python -B -m unittest discover -s pixel_buffer/optimization -p 'test_*.py' -v`, `.raven/implement-logs/recheck-unittest-lean-mut.log`): **exit 0** (`Ran 30 tests in 1.052s — OK`).
  - Full real `_run_lean_mutation` (`pristine → mutated → restored` via `.raven/raven lean prove` + Lean `4.36.0`, `.raven/implement-logs/recheck-lean-mutation.log`, `.raven/implement-logs/lean-mut-recheck.LHnizbbx/lean-mut.log`): **exit 0** in `4m47s` (`pristine` `axiom audit ok: .../m1-lean-align/Staging.lean` exit `0`, `mutated` error at `(226, 113)` inside `plan_linear_bounds` span `(197, 243)` exit `1`, `restored` `axiom audit ok: .../m1-lean-align/Staging.lean` exit `0` with matching SHA-256).

## Handoff to Test Node

Remaining work owned by the `test` / `verify` nodes (per workflow split — only the verifier runs the full suite):
- Implement `pixel_buffer/optimization/check.py` (and modular `check_*.py` / verdict-parser `test_*.py` helpers) covering all 10 required stages (`lean`, `vectors`, `quint`, `replay`, `debug`, `speed`, `deps`, `native` including nested `pixel_buffer/region/check.py`, `mutations` covering all 6 exact pristine/mutated/restored controls, and full 5-round × 120-frame `benchmark`), plus atomic `manifest.json` publication.
- Run the full verification gate (`mise run build:raven`, `mise exec -- python -B pixel_buffer/optimization/check.py`, `mise run verify:pixel-buffer`) under a fresh empty `RIELA_VIDEO_EVIDENCE` directory under `.raven`.
