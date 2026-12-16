# Ordered Video Layers in One Metal Pass — Design Review

## Verdict

**APPROVED (`approved: true`)**

Independently re-audited the revised [pixel_buffer/batch/design.md](design.md) against [.riela/workflows/layer-batch/README.md](../../.riela/workflows/layer-batch/README.md), [AGENTS.md](../../AGENTS.md), [docs/gpui-blade-metal.md](../../docs/gpui-blade-metal.md), [pixel_buffer/design.md](../design.md), [pixel_buffer/region/design.md](../region/design.md), [.agents/skills/odin-package-design/SKILL.md](../../.agents/skills/odin-package-design/SKILL.md), the existing `pixel_buffer/` and `pixel_buffer/region/` implementations and verification harnesses (`api.odin`, `pool.odin`, `decisions/decisions.odin`, `decisions/region.odin`, `pool_test.odin`, `benchmark_test.odin`, `check.py`, `region/check.py`, `region/check_vectors.py`, `region/check_traces.py`, `region/check_native.py`, `region/check_mutations.py`, `region/check_benchmark.py`, `region/region.qnt`), and `gputest/sample.odin`.

All three prior blocking findings and all five non-blocking notes have been resolved completely and consistently across the API specification, pure reducer, native preflight loop, Lean theorem inventory, differential vectors, Quint model/replay, hardware acceptance tests, mutation controls, and benchmark adoption gate. No unresolved requirements or blocking defects remain.

Only [pixel_buffer/batch/design-review.md](design-review.md) was written.

---

## Resolution Verification of Prior Blocking Findings

1. **Target extent `(tw, th)` precedence (Priority 8 > Priority 9) — RESOLVED**
   - [design.md §3.2](design.md#L177-L193) adds Step 3b (`tw < 1 || tw > MAX_AXIS || th < 1 || th > MAX_AXIS -> .Target`) immediately after `frame_fail != .None` in `prepare_batch` (plus defensive `s.capacity` range validation in Step 2), aligning `prepare_batch` strictly with [§4.1 Priority 8 > Priority 9](design.md#L222-L234).
   - [§5.1](design.md#L310-L325) mirrors Step 3b in `Batch.lean`'s `prepareBatch` and `BatchEligible`, adds Theorem 4 (`batch_target_extent_precedence`, bringing the audited theorem inventory to 12), and restricts Theorem 6 (`batch_first_failure_precedence`) to valid `tw, th ∈ 1..16384`.
   - [§5.2](design.md#L338) adds explicit differential vectors covering `(frame_fail = .None, tw/th ∈ {0, 16385, u64_max})` paired with invalid layer 0 across all per-layer failure modes.

2. **`draw_layers` native observation loop & `finish_batch` capacity guard — RESOLVED**
   - [design.md §4.1](design.md#L240-L256) specifies the exact 6-step native sequence: Priority 4 count check short-circuits before `observe_frame` and before indexing stack `inputs`; `frame_fail != .None` skips the per-layer loop completely; `inputs[i]` is populated with all raw layer fields before any early `break`; and the loop breaks on 9a–9f, 9g–9h (`observe_layer_source`), and 9i–9k (`dec.plan_region(...).status != .Ok`) before advancing to `i + 1`. Every outcome still flows through `dec.prepare_batch` as the single authoritative reducer, and no invalid ticket can index `n.leases` or leak `faults.layer_source_device` consumption past an earlier failure.
   - [§3.2](design.md#L199-L203) guards `finish_batch` Step 4 with `s.capacity >= 1 && s.capacity <= MAX_SLOTS` prior to unsigned conversion and bounds-checks `req.count` and every visible `req.slots[i]` against `s.capacity`, making `finish_batch` total and panic-free on arbitrary inputs.
   - [§6.2](design.md#L404) requires explicit `pixel_buffer/batch_test.odin` assertions that `faults.layer_source_device` remains unconsumed on count, frame, earlier ticket/alpha (9a–9f), and earlier geometry (9i–9k) failures.

3. **Benchmark adoption/regression gates & clarifications — RESOLVED**
   - [design.md §7.3](design.md#L468-L484) tightens the `N = 1` single-layer `encode_ns` non-regression ceiling to `<= max(+5%, +2_000 ns)` (pooled and paired median) with explicit `p95` tail bounds; adds explicit `N = 2` adoption thresholds (`encode_ns >= 5%` with `>= 5/6` rounds and `IQR / median <= 0.50`) alongside `N = 4` (`>= 15%`) and `N = 8` (`>= 25%`); gates `commit_wait_ns` (`<= +5%` median) and `total_ns` (`<= +5%` median) plus pooled/paired `p95` tail bounds across all 8 `(path, N)` configs; requires valid `gt.memory()` samples and explicit post-drain / post-destroy memory growth bounds (`<= 4 MiB` across rounds, `<= +8 MiB` post-destroy vs init); and specifies fail-closed `VERDICT=INCONCLUSIVE` / `VERDICT=REGRESSION` diagnostics.
   - [§7.1–§7.2](design.md#L425-L458) clarify that `regions: [8]Region` are preallocated outside the frame loop while stack `[8]Layer` assembly occurs inside `t_enc0..t_enc1`, that `bench-counts` emits `VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer` via `ObjC.class_getName(ObjC.object_getClass(...))`, and that `submits_observed = F*N` is tracked distinctly from `gpu_commits = F`.

4. **Prior non-blocking notes — RESOLVED**
   - `batch.qnt` explicitly specifies `disp[c] == 4` (`Discarded`) sibling-cancel, pending-poll, redraw-`Phase`, and reset semantics ([§5.3](design.md#L351-L365)).
   - Strict replay tracks `leaks=0 bad_frees=0` in both debug and speed builds and tests empty-trace and init-only-trace negative controls alongside falsified-field, extra-JSON-field, and `quint shrink` ([§5.3](design.md#L367-L371), [§8.1](design.md#L501)).
   - Mutation #2 (`batch-pipeline-elide`) uses `-vet`-clean `|| true`, and `test_benchmark_batch` is required `-vet`-clean across all flag combinations ([§7.1](design.md#L422), [§8.1](design.md#L499)).
   - Mutation #6 (`batch-skip-pipeline-switch`) specifies a valid 1:1 Premultiplied contrast (`S = (120, 60, 100), A = 128` over `B = (40, 80, 120)`) producing an unambiguous unclamped RGB delta ([§8.1](design.md#L503)).
   - Lean `--run` uses positional `lean --run pixel_buffer/batch/Batch.lean <keys.tsv>` ([§5.1](design.md#L308), [§5.2](design.md#L330)).

---

## Audit Summary by Review Dimension

- **Boundaries & Parent Compatibility ([§2](design.md#L23-L73), [§3.1](design.md#L78-L124)):** Edits stay strictly under `pixel_buffer/`, with zero Metal/CV types in public additions, zero changes to existing public signatures, enum discriminants, or `decisions/{decisions,region,staging}.odin`, exact preservation of all parent mutation anchors (including the unique scissor anchor in `pool.odin` via shared `encode_layer` and `retire_slot`), `@(test)` on its own line for `pixel_buffer/check.py:declared_tests`, and exact `deps.py` + `otool -L` + visibility closures.
- **Encoding, Atomicity & Ownership ([§4](design.md#L207-L300)):** Shared `open_overlay_encoder`, `encode_layer`, and `source_aliases_target` guarantee identical semantics between single and batched draws, zero fallible operations after the first primitive, all-hidden zero-encoder short-circuit, consecutive pipeline-bind elision, zero transient Odin allocations, independent per-visible `cmd->retain()`, independent arbitrary-order retirement/cancel/destroy, and exact counter conservation.
- **Proofs, Differential Vectors & Quint Replay ([§5](design.md#L304-L371)):** 12 universally-quantified Raven-audited Lean 4 theorems cover every preflight precedence, uniqueness, all-hidden, rollback, commit conservation, and pipeline-bind property; keyed debug/speed differential vectors cross-check Lean, Odin, and Python; the 4-slot / 2-command Quint model and strict `quint-odin` ITF replay cover directed scenarios and seeds `41`/`73` with negative controls and shrink.
- **Hardware Acceptance, Mutations, Nested Region & Evidence ([§6](design.md#L375-L415), [§8](design.md#L488-L531)):** `MTL_DEBUG_LAYER=1` readback consumer verifies byte-exact sequential parity and independent CPU oracle across heterogeneous Direct/Copy inputs, all 8 orientations, translucent draw-order overlaps, pipeline coalescing, skips, capacity 8/16, and invalid later layers; 7 pristine/failing/restored mutations discriminate distinct regressions; nested `pixel_buffer/region/check.py` runs inside the `native` stage with a fresh `<evidence>/region-evidence` destination and independent manifest validation; atomic `RIELA_VIDEO_EVIDENCE/manifest.json` publication covers all 10 required stage logs.
- **Benchmark Feasibility & Rigor ([§7](design.md#L418-L484)):** Separate uninstrumented `bench-speed` vs validated `bench-counts` runs, 6 rotating paired rounds after warmup across `N ∈ {1, 2, 4, 8}` × `{Direct, Copy}`, `28.125 MiB` working set safely below the `64 MiB` Copy staging idle budget, realistic multi-layer `encode_ns` improvement gates (`>= 5% / 15% / 25%`) paired with strict `N = 1` non-regression, `commit_wait_ns` / `total_ns` / `p95` / memory-after-drain gates, and fail-closed `INCONCLUSIVE` / `REGRESSION` diagnostics.

---

## Non-Blocking Implementation Notes

1. **`ObjC` import hygiene under `-vet` in `pixel_buffer/benchmark_test.odin`:** Because `test_benchmark_batch` is gated by `when PIXEL_BUFFER_BATCH_BENCH`, avoid placing an `import ObjC "core:sys/darwin/ObjectiveC"` in `benchmark_test.odin` that would become unused when `PIXEL_BUFFER_BATCH_BENCH=false` (during parent `pixel_buffer/check.py` and `pixel_buffer/region/check.py` `-vet` runs). Instead, expose a small package-private test helper (e.g., `batch_objc_class_name` in `pixel_buffer/batch_test.odin`, which is always compiled under `odin test pixel_buffer`) and call it from both `batch_test.odin` and `test_benchmark_batch`.
2. **Signed integer arithmetic for memory-after-drain deltas:** In `check_benchmark.py`, compute `mem_after_round[5].device_allocated - mem_after_round[0].device_allocated` and `mem_post_destroy.device_allocated - mem_init.device_allocated` as signed integers so a decrease in `device_allocated` cleanly passes the `<= 4 MiB` / `<= 8 MiB` growth bounds without underflow.
