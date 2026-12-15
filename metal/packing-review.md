# CPU Quad Packing Final Review

## Verdict

**APPROVED** — All correctness, public API, arm64 codegen, Lean proof, differential test, GPU readback, and paired benchmark gates are satisfied. Both blocking findings (`H1`, `M1`) and the non-blocking comment note (`L1`) from the prior review have been resolved and independently re-verified.

Variant 2 (SIMD, default `QUAD_PACK_VARIANT :: #config(GEKKO_QUAD_PACK, 2)`) delivers reproducible CPU median savings of **+51.2% / +61.9% / +66.7%** (`+59.3 / +236.7 / +927.6 µs`) on `solid 1024 / 4096 / 16384` in `.raven/quad-pack-check.log` (corroborated by **+51.0% / +63.4% / +68.3%** in `.raven/packing-r2-bench-v2.log`), **+15.4% to +73.8%** savings across all 5 clipped and culled controls (15/15 runs positive), exact BGRA8Unorm readback equality with baseline `ca6d94b32d09d98da66b5eeb4b89c0aa26f8a068`, unchanged GPU medians (`-0.19%` to `+0.37%`), and zero regressions in draw counts, uploaded bytes, ordering, scissor, or blending.

---

## Resolution of Prior Review Findings

1. **`H1` (High — `> 2^53` double-rounding fallback in `-o:speed` `emit_quads`) — RESOLVED & VERIFIED**
   - `metal/pack.odin:177-181` moves the `!t.exact_f64` fallback into `@(private = "file", cold, optimization_mode = "none") pack_record_wide :: #force_no_inline proc(dst: ^Quad_Constants, box: Pixel_Box, rgba: [4]f32, w, h: int)`, invoked by `pack_record_simd`, `pack_record_scalar`, and `pack_quad` (variant 0) when `w > 1 << 53 || h > 1 << 53`.
   - Independent `otool -tv` audit of the exact benchmark binary `.raven/quad-pair.w3bcfnge/compare` built during `.raven/quad-pack-check.log` confirms:
     - `_gekko_metal::emit_quads` (`316` instructions) computes `w26 = (w > 1 << 53 || h > 1 << 53)` (`0x10000d0d8–0x10000d0f0`) and branches out of line (`0x10000d374: cbnz w26, 0x10000d434`) to call `_gekko_metal::[pack.odin]::pack_record_wide`.
     - `_gekko_metal::[pack.odin]::pack_record_wide` (`66` instructions) contains **zero** `scvtf.2d` or `fcvtn` instructions and calls `_gekko_metal::ndc_x` and `_gekko_metal::ndc_y` directly (`scvtf s0, x0; scvtf s1, x1; fadd; fdiv; fadd/fsub`).
     - The fast path (`w, h <= 2^53`, where `int64 -> f64` is exact so `scvtf.2d` + `fcvtn` cannot double-round) emits `fdiv.2d`, `fmul.2d`, `fadd.2d (-0.5)`, `frintp.2d`, branchless clamp/collapse, `fadd.4s`, `fdiv.4s`, `fadd.4s (-1.0)`, `fsub.4s (1.0 - v)`, and bit-exact RGBA `stp` copies, with **zero** FMA instructions (`fmadd`/`fmsub`/`fnmadd`/`fnmsub`/`fmla`/`fmls` = 0) and **zero** reciprocal approximations (`frecpe`/`frecps` = 0).
   - `metal/pack_test.odin:183-210, 404-434` adds `#force_no_inline pack_loop_like_emit` matching `emit_quads`'s `pack_target` + `pack_quad` inlining shape and an unoptimized `#force_no_inline` scalar `reference_record` oracle, asserting both oracle equality and exact hex bits `0xbf4ccccd` (X axis) and `0x3f4ccccd` (Y axis) on `pixels = {(1<<53)+(1<<29)+1, 20}` and `{20, (1<<53)+(1<<29)+1}` under both `-debug` and `-o:speed`.

2. **`M1` (Medium — Public API exports in `metal/pack.odin`) — RESOLVED & VERIFIED**
   - Audited all 13 top-level declarations in `metal/pack.odin`: all 9 package-internal items (`QUAD_PACK_VARIANT`, `Pack_Target`, `pack_target`, `pack_box_reference`, `pack_box_scalar`, `pack_box_simd`, `pack_record_scalar`, `pack_record_simd`, `pack_quad`) are annotated `@(private)`, and all 4 file-internal helpers (`fin`, `clamp_edge`, `pack_prepare`, `pack_record_wide`) are annotated `@(private = "file", ...)`.
   - Zero new symbols are exported from `package gekko_metal`.

3. **`L1` (Low — Stale header benchmark range in `metal/pack.odin`) — RESOLVED & VERIFIED**
   - `metal/pack.odin:13-17` cites the post-fix measured ranges (`51.0%–68.3%` on `solid 1024–16384`, `16.9%–67.5%` on clipped/culled controls) matching `metal/packing-tests.md`.

---

## Gate-by-Gate Audit

### 1. Scope, Public APIs, and Invariants — **PASS**
- **Scope:** Tracked modifications are confined to `metal/renderer.odin`, `metal/Batch.lean`, and `metal/Geometry.lean`; new files in `metal/` are `pack.odin`, `pack_test.odin`, and `packing-*.md`. Confirmed zero diff against `ca6d94b32d09d98da66b5eeb4b89c0aa26f8a068` in `metal/geometry.odin` and `metal/shaders.metal`. All 19 original tests, `bench/`, and `mise.toml` are untouched.
- **Public API & Borrowed Callers (`metal/renderer.odin`):** `encode_quads` and `encode_quads_stats` retain identical signatures, defaults, pre-validation stats zeroing, validation precedence, static error strings, Clear/Store on zero hits, and single `endEncoding()`. `emit_quads` returns before binding only on `len(quads) == 0 || r == nil || enc == nil || r.pipeline == nil`, binds `r.pipeline` once before returning on `!target.ok`, preserves caller viewport/scissor/blending, retains strict `QUAD_BATCH_CAPACITY == 127` (`4,064 < 4,096` B) and 32-byte `Quad_Constants`, additive `stats`, zero per-frame heap allocation, zero mutable globals, zero GPU waits, and zero persistent in-flight buffers. Compatible with all real callers (`encode_quads_stats`, `metal/demo`, `bridge/demo`, `window/demo`, `text/composite.odin`, `text/interleave_test.odin`, `text/bench_interleave`, `paths/gpu_test.odin`).
- **Arithmetic & Edge Cases (`metal/pack.odin`):**
  - `fin(v)` (`abs(v) <= math.F64_MAX`) matches `finite(v)` on NaN, `±Inf`, `±0`, subnormals, and `±F64_MAX`.
  - Early exits use ordered comparisons (`!(v > 0)`) and strictly imply `quad_pixel_box` rejection; survivors validate all 4 `f32` channels in `[0, 1]`, all 8 `f64` rect fields finite, and all 4 far-edge sums `origin + extent` finite **before** clamping (`max`/`min` operand order matches `metal/geometry.odin:79-82`).
  - Per-lane operation order in `pack_box_simd` and `pack_record_simd` matches `edge_to_pixel`, `ndc_x`, and `ndc_y` exactly without reciprocals, reassociation, fast math, or FMA contraction.

### 2. Lean Proofs — **PASS**
- `metal/Geometry.lean`: `span_empty` and `collapse_iff_empty` compile cleanly with no `sorry` or extra axioms (`20 declarations, 19 theorems, only propext/Classical.choice/Quot.sound`).
- `metal/Batch.lean`: `gate`, `early`, `refItems`, `candRun`, `run_none_list`, `early_eq`, `cand_eq_ref`, `candidate_batching_correct`, `early_and_full`, `predicate_decomposition`, `paired_edges_scalar`, and `ndc_lanes_scalar` prove target hoisting, early rejection, lane pairing/interleaving, and composition with `batching_correct` (`89 declarations, 43 theorems, only propext/Classical.choice/Quot.sound`).
- Both files explicitly state their scope boundary (interval and sequence structure only; IEEE-754 rounding, codegen, and GPU blending are established by differential tests and device readback).

### 3. Differential Coverage & Independent Verification — **PASS**
- All 19 original tests are preserved unchanged, and `metal/pack_test.odin` adds 9 comprehensive CPU and GPU differential tests (28 tests total):
  - CPU differential (`pack_cpu_fuzz_matches_oracle`, `pack_cpu_random_bits_match_oracle`, `pack_cpu_special_fields`, `pack_cpu_center_ties`): compares variants 1, 2, and `pack_quad` against unoptimized scalar `reference_record` on visibility, pre-narrowing `Pixel_Box`, and all 32 record bytes (bitwise), checking unchanged input and untouched slot on miss across NaN, `±Inf`, `±0`, subnormals, extreme finite values, hidden-by-clip sum overflow on all four far edges, positive width lost to rounding, `-0.0` RGB / `-0.0` alpha, exact midpoint NDC, slivers, odd scales, `1×1`, `2^24` pre-narrowing boundary, exact half-center ties and `±1` ULP neighbors, and `> 2^53` non-inlined emit-shaped loops.
  - GPU differential (`pack_gpu_matches_frozen_reference`, `pack_gpu_invalid_extent_draws_nothing`, `pack_gpu_exact_batch_boundaries`, `pack_gpu_invalid_pixels_and_wrappers`, `pack_gpu_pipeline_bind_and_interleave`): compares `emit_quads`, `encode_quads`, and `encode_quads_stats` against frozen baseline `emit_quads_frozen` on device with zero BGRA8Unorm byte differences across counts `0..1000`, exact visible boundaries `0, 1, 126..128, 253..255, 381..382, 398` with injected misses and straddling translucent overlaps, opaque and transparent clears, seeded additive and nil stats, standalone failure resets, invalid logical/pixel extents, distinguishable prior-pipeline bind probes for all zero-draw paths, narrow caller scissor, and intervening foreign draws.

Independent foreground checks executed on `HEAD` (`44ef05e`, Odin `dev-2026-12-nightly:709b1cf`, `raven-cli 1`):

| Foreground command | Final exit | Complete log path | Result |
| --- | ---: | --- | --- |
| `.raven/raven lean prove metal/Geometry.lean` | 0 | `.raven/packing-review2-Geometry.log` | `axiom audit ok` (20 decls, 19 theorems) |
| `.raven/raven lean prove metal/Batch.lean` | 0 | `.raven/packing-review2-Batch.log` | `axiom audit ok` (89 decls, 43 theorems) |
| `odin check metal -vet -no-entry-point` | 0 | `.raven/packing-review2-check.log` | Clean (no warnings/errors) |
| `mise run verify:packages` | 0 | `.raven/packing-review2-deps.log` | All dependency rules pass |
| `odin build metal/demo -vet -out:.raven/packing-review2-metal-demo` | 0 | `.raven/packing-review2-demo.log` | Clean build (not launched) |
| `odin test metal -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/packing-review2-debug` | 0 | `.raven/packing-review2-debug.log` | 28/28 passed, 0 leaks |
| `odin test metal -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/packing-review2-speed` | 0 | `.raven/packing-review2-speed.log` | 28/28 passed, 0 leaks |

Also verified all `.log` and `.csv` files referenced in `metal/packing-tests.md` exist on disk and are complete (including variants 0, 1, and 2 in `-debug` and `-o:speed`).

### 4. Verification & Paired Benchmark Log Audit — **PASS**

Audited `.raven/quad-pack-check.log` (the `verify` step artifact):
- **Commands & exit statuses:**
  - `mise run test:metal` — exit `0` (28/28 tests with Metal API Validation Enabled, `metal/demo` build, `Geometry.lean` and `Batch.lean` axiom audits).
  - `mise exec -- odin test metal -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/quad-pack-tests` — exit `0` (28/28 tests with Metal API Validation Enabled, 0 leaks).
  - `mise run bench:quad-pair` — exit `0` (baseline `ca6d94b32d09d98da66b5eeb4b89c0aa26f8a068`, `MTL_DEBUG_LAYER=0`, artifacts in `.raven/quad-pair.w3bcfnge`).
- **Run & scene integrity:** Confirmed exactly **3 runs**, each containing **28 unique rows (14 unique scenes × modes 0 and 1)**, matching `.raven/quad-pair.w3bcfnge/pair-{0,1,2}.csv` byte-for-byte, with exact baseline BGRA8Unorm readback equality and exact visible/draw/byte assertions on every scene.

#### Paired CPU & GPU Results from `.raven/quad-pack-check.log` (3 runs × 14 scenes)

| Scene | Vis | Draws | Base CPU med µs | Cand CPU med µs | CPU saving % (r0, r1, r2) | Med % | MAD % | Spread % | Delta µs | Base/Cand CPU p95 µs | Base/Cand GPU med µs | GPU saving % | Base/Cand GPU p95 µs |
| --- | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| solid 0 | 0 | 0 | 13.71 | 14.00 | +6.2, -5.9, -2.1 | -2.1% | 3.75% | 12.1% | -0.29 | 56.1 / 50.3 | 22.25 / 22.25 | -0.19% | 22.5 / 22.8 |
| solid 1 | 1 | 1 | 21.50 | 24.54 | -14.1, -26.6, -30.8 | -26.6% | 4.17% | 16.7% | -4.37 | 77.5 / 115.6 | 160.50 / 160.33 | +0.10% | 162.5 / 162.1 |
| solid 32 | 32 | 1 | 16.96 | 16.12 | -1.4, +10.6, +4.9 | +4.9% | 5.69% | 12.0% | +0.83 | 84.8 / 71.8 | 161.17 / 161.25 | +0.00% | 166.5 / 162.5 |
| solid 126 | 126 | 1 | 31.21 | 18.83 | +39.7, +26.4, +29.6 | +29.6% | 3.18% | 13.3% | +12.38 | 171.7 / 87.7 | 163.25 / 163.25 | +0.00% | 165.2 / 164.9 |
| solid 127 | 127 | 1 | 39.12 | 19.83 | +27.5, +49.3, +18.2 | +27.5% | 9.27% | 31.1% | +7.62 | 92.7 / 76.1 | 163.12 / 163.12 | -0.03% | 164.2 / 167.2 |
| solid 128 | 128 | 2 | 34.17 | 27.04 | +4.9, +44.4, +20.9 | +20.9% | 15.97% | 39.5% | +7.12 | 105.3 / 104.0 | 163.12 / 163.17 | +0.03% | 165.3 / 165.3 |
| **solid 1024** | **1024** | **9** | **108.96** | **47.83** | **+61.5, +50.9, +51.2** | **+51.2%** | **0.25%** | **10.6%** | **+59.25** | **230.7 / 137.4** | **189.88 / 189.88** | **+0.00%** | **190.8 / 190.5** |
| **solid 4096** | **4096** | **33** | **371.33** | **141.33** | **+61.2, +66.2, +61.9** | **+61.9%** | **0.78%** | **5.0%** | **+236.71** | **731.6 / 385.8** | **293.58 / 293.75** | **-0.04%** | **311.5 / 873.4** |
| **solid 16384** | **16384** | **130** | **1391.17** | **471.00** | **+65.1, +67.8, +66.7** | **+66.7%** | **1.11%** | **2.7%** | **+927.58** | **3308.6 / 1035.0** | **958.08 / 957.88** | **+0.13%** | **966.0 / 964.0** |
| clipped 128 | 79 | 1 | 27.83 | 25.67 | +7.8, +15.4, +26.8 | +15.4% | 7.65% | 19.0% | +5.50 | 91.4 / 143.4 | 162.96 / 162.92 | +0.03% | 163.4 / 163.8 |
| clipped 1024 | 638 | 6 | 109.42 | 48.00 | +44.9, +62.4, +56.1 | +56.1% | 6.28% | 17.5% | +60.87 | 439.0 / 174.4 | 178.92 / 178.96 | +0.02% | 179.8 / 180.8 |
| clipped 4096 | 2553 | 21 | 302.96 | 120.88 | +57.4, +60.5, +60.0 | +60.0% | 0.43% | 3.1% | +174.25 | 862.7 / 426.9 | 236.42 / 236.42 | +0.04% | 733.5 / 242.0 |
| clipped 16384 | 10213 | 81 | 1075.75 | 351.38 | +67.7, +67.3, +65.0 | +67.3% | 0.36% | 2.7% | +724.38 | 2034.4 / 811.0 | 631.62 / 630.71 | +0.12% | 640.0 / 645.1 |
| culled 16384 | 0 | 0 | 332.21 | 101.79 | +85.7, +58.1, +73.8 | +73.8% | 11.91% | 27.6% | +264.25 | 677.3 / 249.5 | 22.33 / 22.25 | +0.37% | 29.2 / 23.6 |

#### Benchmark Evaluation Notes
- **Large visible workloads (`solid 1024 / 4096 / 16384`):** Every case passes all decision-rule criteria in both `.raven/quad-pack-check.log` (`+51.2% / +61.9% / +66.7%`) and `.raven/packing-r2-bench-v2.log` (`+51.0% / +63.4% / +68.3%`, verified byte-identical to `.raven/quad-pair.mmuz725w/pair-{0,1,2}.csv`): all 3 runs positive, `median > 2 × MAD`, and `median > 0.5 × spread`, with CPU p95 reduced by ~1.7×–3.2×.
- **Clipped & culled controls:** All 5 control scenes are positive in 15/15 runs in `.raven/quad-pack-check.log` (`+15.4%` to `+73.8%`) and 15/15 runs in `.raven/packing-r2-bench-v2.log` (`+16.9%` to `+67.5%`). Zero control regressions.
- **Small scenes & `solid 1` jitter note:** `solid 126/127/128` are positive in all 3 runs (`+20.9%` to `+29.6%`). `solid 0` (`-0.29 µs`) and `solid 32` (`+0.83 µs`) sit within fixed Metal pass overhead. In `.raven/quad-pack-check.log`, `solid 1` (the first non-empty drawing scene after `solid 0`) recorded `-14.1%, -26.6%, -30.8%` (`-4.37 µs` median, spiking to `42.3 vs 55.4 µs` in run 2 — slower than `solid 32` at `17.0 vs 16.1 µs` in the same run). In `.raven/packing-r2-bench-v2.log` on the identical code, `solid 1` measured `-0.3%, +0.0%, +2.4%` (`0.00 µs` median delta, `25.88 vs 25.88 µs`), confirming this is fixed Metal first-draw / clock-ramp jitter rather than candidate regression.
- **GPU times & caveats:** GPU medians agree within `-0.19%` to `+0.37%` on every scene (no GPU regression; identical command stream, draw counts, uploaded bytes, and BGRA8Unorm readback). Three runs provide a descriptive spread on standalone encoding latency rather than a statistical guarantee and do not measure borrowed-only or end-to-end window latency; coordinator independent confirmation and full-suite execution follow.
