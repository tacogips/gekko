# Bounded Linear Staging Optimization — Design Review

## Verdict

**APPROVED (`approved: true`)**

Independently re-audited the revised [design.md](design.md) against [.riela/workflows/import-optimization/README.md](../../.riela/workflows/import-optimization/README.md), [AGENTS.md](../../AGENTS.md), [.agents/skills/odin-package-design/SKILL.md](../../.agents/skills/odin-package-design/SKILL.md), the existing `pixel_buffer/` and `pixel_buffer/region/` implementations and verification suites, the Odin `dev-2026-12` Metal bindings, pinned Raven Lean/Quint tooling, and the empirical logs in `.raven/baseline/` and `.raven/design-probe/`.

All five blocking findings from the prior review pass have been completely and consistently resolved without introducing contradictions, API breaks, or regressions against `pixel_buffer/check.py` or `pixel_buffer/region/check.py`. The specification is sound, feasible on macOS / Apple M4 with Odin `dev-2026-12`, and ready for implementation.

## Scope & Reference Basis

- **Optimization design & empirical logs:** [pixel_buffer/optimization/design.md](design.md), `.raven/baseline/{copy.log,memory.log,linear/}`, `.raven/design-probe/{baseline-region.log,compare.log,compare-validated.log}`.
- **Parent `pixel_buffer/` & `pixel_buffer/region/` code and gates:** [api.odin](../api.odin), [pool.odin](../pool.odin), [decisions/decisions.odin](../decisions/decisions.odin), [pool_test.odin](../pool_test.odin), [benchmark_test.odin](../benchmark_test.odin), [consumer/main.odin](../consumer/main.odin), [check.py](../check.py), [region/check.py](../region/check.py), [region/check_native.py](../region/check_native.py), [region/check_benchmark.py](../region/check_benchmark.py), [region/check_mutations.py](../region/check_mutations.py).

Only [pixel_buffer/optimization/design-review.md](design-review.md) was modified.

---

## Resolution Verification of Prior Blocking Findings

1. **Zero-safe `Lease` staging attachment (§4.1, §4.3, §5.1, §5.3) — RESOLVED:**
   - Replaced `Lease.staging_idx: i32` with 1-based `Lease.staging_entry_plus1: u32` (`0` = none, `1..=u32(capacity)` = entry `staging_entry_plus1 - 1`) and `slot_to_entry_plus1: ^[MAX_SLOTS]u32` in `staging_invariant`.
   - Zero-initialization (`new(Native)`), Direct leases in `import_direct`, `retire_slot` (`lease^ = {}`), `no_staging_reuse` baseline leases, and synthetic `Lease{}` literals in [pool_test.odin](../pool_test.odin#L652-L688) can no longer alias staging entry `0`.
   - Verified against [decisions.odin](../decisions/decisions.odin#L267-L271) that `vacate` clears `sl.phase` and `sl.path` while preserving `sl.gen`, so `retire_slot` passing `n.ledger.slots[i].gen` to `dec.staging_retire` matches the retired ticket's generation exactly.

2. **Complete staging state machine, rollback, counter & validation contract (§3.2, §3.4, §4.2, §4.3) — RESOLVED:**
   - `staging_prepare(st, plan)` is now pure read-only with unused `slot`/`gen` parameters removed.
   - Preconditions, postconditions, and total out-of-domain no-op rules are defined for all seven `staging_*` procedures, including requiring `entries[prep.index].phase == .Empty` in `staging_commit` for both `.Alloc_Empty` and `.Alloc_Evict`.
   - `release_mask` ownership is unambiguous: bit `i` is set iff `entries[i]` just transitioned to `.Empty` (native releases `staging_res[i]`), whereas uncommitted local `(buf, tex)` rolled back via `allocated_fresh` return `release_mask = 0` with `{allocated = 1, released = 1, allocated_bytes = plan.backing_bytes, released_bytes = plan.backing_bytes}` and are released directly by `import_copy`.
   - Step 4 (`staging_evict_for_miss`) now calls `apply_staging_counters(n, ev_fx)` so conservation invariant `I6` holds across every transition (including post-evict allocation failure). Per-pool vs single-pool-max `staging_high_water_*` semantics, mid-acquire peak behavior, and tracked `backing_bytes` (`.Linear = dst_pitch * h`, `.Tiled = row * h`) are clearly specified.
   - `check_copy_texture` now includes `|| should_fail(&faults.tex_device)`, `buf->device() == n.device`, `tex->rootResource() == (^MTL.Resource)(buf)`, and `tex->iosurface() == nil` — all empirically confirmed under `MTL_DEBUG_LAYER=1` in `.raven/design-probe/compare-validated.log`.

3. **Invalid-input contract for `plan_copy_staging` & vector/Quint coverage (§4.2, §5.1–§5.3) — RESOLVED:**
   - `plan_copy_staging` specifies complete domain guards returning zero `Staging_Plan{kind = .None}`, backed by Lean theorem `plan_invalid_none` (10 audited theorems total).
   - `S` vector keys now cover `capacity ∈ {0, 1, 2, 3}`, multi-victim LRU eviction, MRU/LRU tie-breaks, `evict_for_miss`, post-evict-abort, and out-of-domain no-ops.
   - `staging.qnt` extends the content-corruption oracle across all live Copy phases (`Ready`, `Bound`, `In_Flight`), specifies an exact 6-geometry production-scale palette exercising `COPY_IDLE_MAX_BYTES = 64 MiB` (`4096×4096` 2-victim eviction and `5120×4096` oversize immediate release without scaling constants), documents Quint 0.35.0 Rust-backend relative `--out-itf` invocation from trace `cwd`, and adds 5 strict-decoder/falsification negative controls plus `.raven/raven quint shrink` verification.

4. **Benchmark sub-phase timing, Direct non-regression, isolation & concurrent load (§3.3, §6.3) — RESOLVED:**
   - The `#config(PIXEL_BUFFER_OPT_BENCH, false)` zero-import callback timing hook (`opt_bench_mark`/`opt_bench_record` in `api.odin`, injected only by `#+test` `benchmark_test.odin`) captures raw `alloc_ns` and `upload_ns` with counters/tracking/validation off while keeping `core:time` and timing syscalls completely out of production builds.
   - Isolated matched per-arm `Pool`s, scratch-pool parity, four lifecycle capture windows (cold `0..<depth`, steady state `5 × 120` paired alternating rounds, high water, teardown), paired Direct arms (`direct_baseline_1080p` vs `direct_candidate_1080p`) with explicit tolerances and zero-touch accounting, deterministic CPU-bound concurrent load harness with atomic stop/join/destroy, and fail-closed `VERDICT=INCONCLUSIVE_NOISY` diagnostics without lowering pass gates satisfy every benchmark requirement.

5. **Telemetry-off builds, Lean mutation span, exact-span scope & verification mapping (§3.3, §6.1, §6.2, §7) — RESOLVED:**
   - Added explicit `-define:PIXEL_BUFFER_COUNTERS=false -vet -strict-style -warnings-as-errors` build verification for `pixel_buffer`, `pixel_buffer/probe` (built and run under `MTL_DEBUG_LAYER=1`), `pixel_buffer/consumer`, and `pixel_buffer/optimization/consumer` in the `deps` stage.
   - Updated Lean Mutation 1 to check exit `1` with `Staging.lean:<line>:<col>` inside `theorem plan_linear_bounds`'s line span while noting it never substitutes for the clean `lean` stage proof and `#print axioms` audit.
   - Scoped exact-span backing to Linear `copy_rows` and standard `src_pitch * h` poisoned backing to `force_tiled` (`replaceRegion`).
   - Mapped nested `pixel_buffer/region/check.py` (with fresh `<evidence>/region-evidence` and full `manifest.json` / 10-log validation) to the `native` stage, targeted top-level `@(private)` declarations in negative visibility probes, preserved all parent `pool.odin` mutation anchors verbatim, and added a padded-row stride mutation control in `copy_rows`.

---

## Architecture, Boundary & Feasibility Assessment

- **Performance justification:** Controlled M4 probes (`.raven/design-probe/compare.log`, `.raven/design-probe/compare-validated.log`) show bounded reuse + write-combined shared linear `MTLBuffer` + aligned linear `MTLTexture` view + pitch-aware row copy cuts 1080p Copy import median by ~72–75% (`~2.97–3.24 ms` → `~0.82–0.83 ms`) and end-to-end total by ~53–57% (`~4.79–5.29 ms` → `~2.25–2.26 ms`) with neutral GPU sampling time and zero Metal validation diagnostics.
- **Package boundaries & parent gate compatibility:** Inline `Staging_State` and `staging_res` inside `Native` incur zero steady-state Odin allocations; `pixel_buffer/decisions` remains zero-import; `pixel_buffer` preserves exact repository directory closure `{gpu, metal, pixel_buffer, pixel_buffer/decisions}` and the 8-library `otool -L` allowlist; Direct path and `CVMetalTextureCache` semantics remain untouched; existing `pixel_buffer/check.py` (`test_benchmark_direct_vs_copy`, `consumer`, `NATIVE_MUTATIONS`) and `pixel_buffer/region/check.py` (`test_benchmark_region` `AUDIT`/`ALLOC`, `region/consumer`, `scissor` mutation anchor) contracts remain intact.

---

## Non-Blocking Implementation Notes

1. **Bounded eviction loop in `staging_retire`:** Implement the idle-budget eviction loop as a bounded iteration (`for _ in 0 ..< st.capacity` breaking when `st.idle_bytes + bytes <= COPY_IDLE_MAX_BYTES` or no `.Idle` victim remains) rather than an unbounded `while`, ensuring trivial structural termination in Lean 4 and total safety even on arbitrary malformed vector pre-states.
2. **`-vet` cleanliness in `benchmark_test.odin` when `OPT_BENCH == false`:** Because `pixel_buffer/check.py` and `pixel_buffer/region/check_benchmark.py` compile `odin test pixel_buffer` with `-vet -strict-style -warnings-as-errors` and `PIXEL_BUFFER_OPT_BENCH=false`, keep any `core:thread` / `core:sync/atomic` / `core:os` imports referenced by non-`when`-eliminated helper procedures (matching existing `bench_frame`/`report`), and reset `opt_bench.alloc_ns = 0; opt_bench.upload_ns = 0` before each frame in `test_benchmark_optimization` so Direct frames never observe prior Copy timings.
3. **Parent static & test-count checks:** Place `@(test)` on its own line before every new test procedure in `decisions/staging_test.odin`, `optimization_test.odin`, and `benchmark_test.odin` (required by `pixel_buffer/check.py:declared_tests`), and omit build tags on pure headless files (`decisions/staging.odin`, `optimization/vectors/main.odin`, `optimization/replay/main.odin`) while using `#+build darwin` on Darwin-only files (required by `pixel_buffer/check.py:static`).
