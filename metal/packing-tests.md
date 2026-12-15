# CPU Quad Packing Verification & Benchmark Report

## Verdict

**PASS — Variant 2 (SIMD) selected as default (`QUAD_PACK_VARIANT :: #config(GEKKO_QUAD_PACK, 2)`), with all Review findings (`H1`, `M1`, `L1`) fixed and re-verified.**

All Lean proofs, `odin check -vet`, `metal/demo` build, package dependency checks, `-debug` and `-o:speed` test suites with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` across variants 0/1/2 (28/28 tests each, zero memory leaks, zero BGRA readback differences), arm64 disassembly audit of `_gekko_metal::emit_quads`, `pack_record_wide`, and `ndc_x`/`ndc_y`, and fresh paired M4 benchmarks against baseline `ca6d94b32d09d98da66b5eeb4b89c0aa26f8a068` pass. Variant 2 delivers reproducible **51.0% / 63.4% / 68.3%** CPU median savings on `solid 1024 / 4096 / 16384` (+56.3 / +229.0 / +934.7 µs) and **16.9%–67.5%** CPU savings across all clipped and culled controls (every run positive), with identical GPU medians, draw counts, uploaded bytes, and BGRA8Unorm pixels.

## Environment & Tool Versions

- Host: macOS `26.5.2` (`25F84`), `Apple M4`
- Odin: `dev-2026-12-nightly:709b1cf`
- Raven CLI: `.raven/raven` (`raven-cli 1`)
- Baseline commit: `ca6d94b32d09d98da66b5eeb4b89c0aa26f8a068`
- Scope verified: tracked changes confined to `metal/Batch.lean`, `metal/Geometry.lean`, `metal/renderer.odin`; new files in `metal/` are `pack.odin`, `pack_test.odin`, and `packing-*.md`. `metal/geometry.odin`, `metal/shaders.metal`, all 19 original tests, `bench/`, and `mise.toml` are untouched.

## Regressions & Review Findings Found & Fixed

1. **Lean proof failure in `metal/Geometry.lean` (`collapse_iff_empty`):**
   - Initial `.raven/raven lean prove metal/Geometry.lean` failed with exit 1 (`.raven/packing-test-init-Geometry.log`): `by_contra hc` is unavailable in core Lean 4 without Mathlib.
   - Fix: replaced with decidable `by_cases hle : r ≤ l` (`· exact hle` / `· exact False.elim (h l (by unfold InSpan; omega))`).
   - Verified: `.raven/raven lean prove metal/Geometry.lean` passes with exit 0 (`20 declarations, 19 theorems, only propext/Classical.choice/Quot.sound`).

2. **Review H1 — `int64 -> f64 -> f32` double-rounding above `2^53` under `-o:speed` (including Retry 2 fixes):**
   - **Root cause:** On arm64 `-o:speed`, LLVM SLP-vectorizes groups of four `int64 -> f32` conversions into `scvtf.2d` + `fcvtn` (`int64 -> f64 -> f32`). For all integers `<= 2^53` (every real GPU texture), `int64 -> f64` is exact so `scvtf.2d` + `fcvtn` is bit-identical to `scvtf s, x`. Above `2^53` (e.g. `w = (1 << 53) + (1 << 29) + 1`), double rounding produces `0xbf4ccccc` instead of exact scalar `0xbf4ccccd` (and `0x3f800000` instead of `0x3f7ffffc`).
   - **Issues caught and fixed in Retry 2 verification:**
     - `metal/pack.odin` initially used `@(private = "file", no_inline)`, which failed compilation (`.raven/packing-r2-init-check.log`, exit 1: `Unknown attribute element name 'no_inline'`). Replaced with Odin's `@(private = "file", cold, optimization_mode = "none")` and `#force_no_inline proc`, passing `rgba: [4]f32, w, h: int` by value so `Pack_Target` never escapes to memory in `emit_quads`.
     - Disassembly of `#force_no_inline` *without* `optimization_mode = "none"` (`.raven/packing-r2-inspect`) confirmed LLVM still SLP-vectorized the four conversions *inside* `pack_record_wide` (`scvtf.2d` + `fcvtn`, failing `.raven/packing-r2-step2-speed.log` with `rect[0]=0xbf4ccccc want 0xbf4ccccd`). Adding `optimization_mode = "none"` to the cold `pack_record_wide` eliminated SLP vectorization completely; it calls scalar `_gekko_metal::ndc_x` and `_gekko_metal::ndc_y` directly (`scvtf s0, x0` / `scvtf s1, x1`, zero `scvtf.2d`/`fcvtn`).
     - Extended the `!t.exact_f64` guard to `pack_record_scalar` (Variant 1) and `pack_quad` (Variant 0) as well, since LLVM also SLP-vectorized their four adjacent `int64 -> f32` conversions under `-o:speed` (`.raven/packing-r2-v0-speed.log`).
     - Marked `reference_record` in `metal/pack_test.odin` with `@(private = "file", optimization_mode = "none")` + `#force_no_inline` so LLVM `-o:speed` cannot SLP-vectorize the test oracle itself (`.raven/packing-r2-fix-speed.log`), and added `#force_no_inline` `pack_loop_like_emit` matching `emit_quads`'s `pack_target` + `pack_quad` inlining shape without constant folding, asserting both oracle equality and exact hex bits `0xbf4ccccd` (X axis) and `0x3f4ccccd` (Y axis).
   - **Verified:** All 3 variants (`0`, `1`, `2`) pass 28/28 tests in both `-debug` and `-o:speed` with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, and arm64 disassembly of `.raven/quad-pair.mmuz725w/compare` confirms zero `scvtf.2d`/`fcvtn` on the `!exact_f64` fallback path.

3. **Review M1 — Package-private visibility in `metal/pack.odin`:**
   - All 9 internal declarations (`QUAD_PACK_VARIANT`, `Pack_Target`, `pack_target`, `pack_box_reference`, `pack_box_scalar`, `pack_box_simd`, `pack_record_scalar`, `pack_record_simd`, `pack_quad`) are annotated `@(private)` and file-internal helpers (`fin`, `clamp_edge`, `pack_prepare`, `pack_record_wide`) are `@(private = "file")`. Zero new symbols are exported from `package gekko_metal`.

4. **Review L1 — Updated header benchmark comment in `metal/pack.odin`:**
   - Updated lines 13–17 to cite the freshly measured post-fix ranges (`51.0%–68.3%` on `solid 1024–16384`, `16.9%–67.5%` on clipped/culled controls) and reference `metal/packing-tests.md`.

## Negative & Differential Test Coverage (`metal/pack_test.odin`)

- **Review Note 2 — Distinguishable prior-pipeline bind & interleaved pass (`pack_gpu_pipeline_bind_and_interleave`):**
  - Compiles a test-only `prior_pipeline` sharing `QuadConstants` at `buffer(0)` but painting constant opaque magenta `(1, 0, 1, 1)` (releasing all temporary Metal/Foundation objects cleanly).
  - Binds `prior_pipeline`, invokes `emit_quads`, then executes a controlled green follow-up draw without rebinding:
    - Empty `quads` (`nil` and `quads[:0]`): `prior_pipeline` remains bound (magenta), seeded stats untouched.
    - Nonempty all-rejected `quads` with valid extents: `r.pipeline` is bound (green), seeded stats untouched.
    - Nonempty `quads` with invalid `logical_size` (`0`, `-1`, `NaN`, `+Inf`) or invalid `pixels` (`0`, `-1`): `r.pipeline` is still bound before returning (green), seeded stats untouched.
    - Nil guards (`r == nil`, `r.pipeline == nil`, `enc == nil`): `prior_pipeline` remains bound (magenta), seeded stats untouched.
  - Verifies intervening foreign pipeline draws, narrow caller scissor preservation across borrows, and subsequent draws against `emit_quads_frozen` with zero BGRA byte differences and identical additive stats.
- **Exact visible batch boundaries & wrappers (`pack_gpu_exact_batch_boundaries`):**
  - Tests exact visible hit counts `V ∈ {0, 1, 126, 127, 128, 253, 254, 255, 381, 382, 398}` with misses (`NaN`, `+0.0` alpha, `-0.0` alpha, sum overflow, empty clip, zero-center sliver) injected immediately around every 127-instance flush boundary and overlapping translucent fills straddling boundaries `127/128`, `254/255`, `381/382`.
  - Verifies `emit_quads`, `encode_quads`, and `encode_quads_stats` (including pre-zeroing seeded stats and all-rejected clear+store) against `emit_quads_frozen` with zero BGRA differences and exact `((V+126)/127, V, 32*V)` counts.
- **Invalid pixel extents & standalone wrapper failure resets (`pack_gpu_invalid_pixels_and_wrappers`):**
  - Verifies `encode_quads_stats` zeroes caller stats before failing on nil renderer, non-ready renderer, nil command buffer/descriptor, and invalid logical extents (`0`, `-1`, `NaN`, `+Inf`) with exact static error messages and precedence.
  - Verifies borrowed `emit_quads` with invalid `pixels` (`{0, 20}`, `{40, 0}`, `{-3, 20}`, `{40, -1}`) on a valid texture leaves clear color and seeded stats untouched.
- **Expanded CPU edge cases & `> 2^53` non-inlined loop test (`pack_cpu_special_fields`, `pack_cpu_fuzz_matches_oracle`, `pack_cpu_random_bits_match_oracle`, `pack_cpu_center_ties`):**
  - Reports variant, seed, input bits, target, and first differing lane on mismatch; verifies input unchanged bitwise and miss leaves destination slot untouched.
  - Covers NaNs, `±Inf`, `±0`, subnormals, extreme finite values, hidden-by-clip sum overflow on all four far edges, positive width lost to rounding (`1e20 + 1.0 == 1e20`), `-0.0` alpha rejection, `-0.0` RGB preservation, exact midpoint NDC (`+0.0` sign), one-center and zero-center slivers, negative origins, `1×1` target, `2^24` pre-narrowing pixel-box boundary (`16_777_217`), exact half-center ties and `±1` ULP neighbors, and `> 2^53` targets (`(1 << 53) + (1 << 29) + 1`) via `#force_no_inline` `pack_loop_like_emit` against unoptimized scalar `reference_record` plus exact bit assertions (`0xbf4ccccd` / `0x3f4ccccd`).

## Foreground Verification Command Index

All commands were executed in the foreground from `.` on the final source state, with complete stdout/stderr logs saved under `.raven/`.

| Foreground command | Final exit | Complete log path | Result |
| --- | ---: | --- | --- |
| `.raven/raven lean prove metal/Geometry.lean` | 0 | `.raven/packing-r2-final-Geometry.log` | `axiom audit ok: metal/Geometry.lean (20 declarations, 19 theorems, only propext/Classical.choice/Quot.sound)` |
| `.raven/raven lean prove metal/Batch.lean` | 0 | `.raven/packing-r2-final-Batch.log` | `axiom audit ok: metal/Batch.lean (89 declarations, 43 theorems, only propext/Classical.choice/Quot.sound)` |
| `odin check metal -vet -no-entry-point` | 0 | `.raven/packing-r2-final-check.log` | Clean (no warnings/errors) |
| `odin build metal/demo -vet -out:.raven/metal-demo` | 0 | `.raven/packing-r2-final-demo-build.log` | Clean build (not launched) |
| `mise run verify:packages` | 0 | `.raven/packing-r2-final-deps.log` | All package dependency constraints satisfied |
| `odin test metal -vet -debug -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/packing-r2-final-debug` | 0 | `.raven/packing-r2-final-debug.log` | Default (variant 2): 28/28 passed, 0 leaks |
| `odin test metal -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/packing-r2-final-speed` | 0 | `.raven/packing-r2-final-speed.log` | Default (variant 2): 28/28 passed, 0 leaks |
| `odin test metal -vet -debug -define:GEKKO_QUAD_PACK=0 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/packing-r2-final-v0-debug` | 0 | `.raven/packing-r2-final-v0-debug.log` | Variant 0: 28/28 passed, 0 leaks |
| `odin test metal -vet -o:speed -define:GEKKO_QUAD_PACK=0 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/packing-r2-final-v0-speed` | 0 | `.raven/packing-r2-final-v0-speed.log` | Variant 0: 28/28 passed, 0 leaks |
| `odin test metal -vet -debug -define:GEKKO_QUAD_PACK=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/packing-r2-final-v1-debug` | 0 | `.raven/packing-r2-final-v1-debug.log` | Variant 1: 28/28 passed, 0 leaks |
| `odin test metal -vet -o:speed -define:GEKKO_QUAD_PACK=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/packing-r2-final-v1-speed` | 0 | `.raven/packing-r2-final-v1-speed.log` | Variant 1: 28/28 passed, 0 leaks |
| `mise run bench:quad-pair` (Final post-fix Variant 2 default) | 0 | `.raven/packing-r2-bench-v2.log` | 3×28 rows valid; CSVs in `.raven/quad-pair.mmuz725w/pair-{0,1,2}.csv` |
| `mise run bench:quad-pair` (Earlier Variant 1 comparison) | 0 | `.raven/packing-bench-v1.log` | 3×28 rows valid; CSVs in `.raven/quad-pair.wwqml5p6/pair-{0,1,2}.csv` |

## Arm64 Speed-Build Codegen Audit

Inspected `otool -tv` disassembly of `_gekko_metal::emit_quads`, `_gekko_metal::[pack.odin]::pack_record_wide`, `_gekko_metal::ndc_x`, and `_gekko_metal::ndc_y` from the final `-o:speed` benchmark binary `.raven/quad-pair.mmuz725w/compare` (saved to `.raven/packing-r2-disasm-emit.txt`, `.raven/packing-r2-disasm-wide.txt`, and `.raven/packing-r2-disasm-ndc.txt`):

- **Hot loop (`_gekko_metal::emit_quads`, 318 lines):**
  - `pack_box_simd` and `pack_record_simd` inline cleanly with zero `_math::modf_f64` calls inside the loop.
  - Edge scaling & rounding: `fdiv.2d`, `fmul.2d`, `fadd.2d` (`-0.5`), `frintp.2d` (hardware IEEE-754 round-to-`+∞` ceiling), followed by branchless clamp and collapse (`fcmgt.2d`, `fcvtzs.2d`, `bsl.16b`, `and.16b`, `cmgt.2d`).
  - Fast-path (`w, h <= 2^53`, `exact_f64 == true`): `cbnz w26, 0x10000d434` falls straight through to `scvtf.2d` + `fcvtn`/`fcvtn2` (exact for `<= 2^53`), `fadd.4s` (`2*p`), `fdiv.4s`, `fadd.4s` (`-1.0`), `fsub.4s` (`1.0 - v`), `ext.16b`/`zip2.4s`, and `str q6, [x0]`. Zero `v28` fallback vectorization or inline fallback instructions remain in the hot loop.
  - **No FMA contraction or relaxed math:** verified `0` occurrences of `fmadd`, `fmsub`, `fnmadd`, `fnmsub`, `fmla`, or `fmls` in `_gekko_metal::emit_quads`. Real divides (`fdiv.2d`, `fdiv.4s`) are preserved in every lane; no reciprocal approximation.
- **Cold `> 2^53` fallback (`_gekko_metal::[pack.odin]::pack_record_wide` + `_gekko_metal::ndc_x` / `_gekko_metal::ndc_y`):**
  - On `!exact_f64`, `emit_quads` branches out of line to `0x10000d434` and calls `_gekko_metal::[pack.odin]::pack_record_wide`.
  - `pack_record_wide` (`@(private = "file", cold, optimization_mode = "none")`, `#force_no_inline`) emits **zero** `scvtf.2d` or `fcvtn` instructions and calls `_gekko_metal::ndc_x` and `_gekko_metal::ndc_y` directly for each edge.
  - `_gekko_metal::ndc_x` and `_gekko_metal::ndc_y` emit pure scalar `scvtf s0, x0`, `scvtf s1, x1`, `fadd s0, s0, s0`, `fdiv s0, s0, s1`, and `fadd`/`fsub` with `±1.0`.

## Paired Benchmark Results (`mise run bench:quad-pair`)

All runs used the coordinator's unchanged `bench/quads/paired.py` (`MTL_DEBUG_LAYER=0`, `-o:speed`, 1600×1200 target, 10 warmups + 61 alternating samples per mode, exact BGRA8Unorm readback equality and exact visibility/draw/byte assertions on every scene).

### Final Default — Variant 2 (SIMD, post-H1/M1/L1 fixes)

- Complete log: `.raven/packing-r2-bench-v2.log` (exit 0)
- CSV paths:
  - `.raven/quad-pair.mmuz725w/pair-0.csv`
  - `.raven/quad-pair.mmuz725w/pair-1.csv`
  - `.raven/quad-pair.mmuz725w/pair-2.csv`

| Scene | Vis | Draws | Base CPU med (min–max) µs | Cand CPU med (min–max) µs | Base CPU p95 med µs | Cand CPU p95 med µs | CPU saving % (r0, r1, r2) | Med % | MAD % | Spread % | Delta µs | Base GPU med µs | Cand GPU med µs | GPU p95 (B/C) µs | GPU saving % (med, MAD) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| solid 0 | 0 | 0 | 20.46 (19.8–21.2) | 20.33 (20.0–22.7) | 32.9 | 44.9 | -1.1, +0.6, -7.1 | -1.1% | 1.66% | 7.7% | -0.21 | 22.08 | 22.12 | 23.2/23.2 | -0.19%, 0.19% |
| solid 1 | 1 | 1 | 25.88 (25.8–29.0) | 25.88 (25.9–28.3) | 47.0 | 42.6 | -0.3, +0.0, +2.4 | +0.0% | 0.32% | 2.8% | +0.00 | 159.92 | 160.00 | 160.8/160.9 | +0.03%, 0.05% |
| solid 32 | 32 | 1 | 30.00 (29.9–32.7) | 28.54 (27.8–31.4) | 53.9 | 60.0 | +7.1, +4.9, +4.1 | +4.9% | 0.78% | 3.0% | +1.46 | 161.00 | 160.92 | 163.0/162.8 | +0.05%, 0.03% |
| solid 126 | 126 | 1 | 37.38 (35.1–43.2) | 31.50 (27.3–37.1) | 81.0 | 62.0 | +15.7, +22.2, +14.1 | +15.7% | 1.63% | 8.1% | +6.08 | 162.92 | 162.92 | 163.6/163.6 | +0.00%, 0.00% |
| solid 127 | 127 | 1 | 38.33 (34.7–45.4) | 32.79 (28.1–38.5) | 81.2 | 101.1 | +14.5, +19.0, +15.1 | +15.1% | 0.60% | 4.5% | +6.58 | 163.12 | 163.25 | 164.2/289.5 | -0.08%, 0.05% |
| solid 128 | 128 | 2 | 38.00 (36.5–46.7) | 30.67 (29.3–36.0) | 95.1 | 71.9 | +19.3, +19.7, +22.8 | +19.7% | 0.36% | 3.5% | +7.33 | 163.08 | 163.17 | 164.4/164.6 | -0.08%, 0.00% |
| **solid 1024** | **1024** | **9** | **115.62 (106.7–123.1)** | **56.67 (50.4–68.0)** | **167.2** | **101.3** | **+51.0, +52.8, +44.8** | **+51.0%** | **1.76%** | **8.0%** | **+56.29** | **189.88** | **189.88** | **210.8/190.8** | **+0.00%, 0.00%** |
| **solid 4096** | **4096** | **33** | **364.75 (361.2–392.3)** | **137.58 (132.2–139.8)** | **671.0** | **214.2** | **+63.4, +64.4, +62.3** | **+63.4%** | **0.97%** | **2.1%** | **+228.96** | **294.62** | **294.79** | **657.9/303.4** | **+0.06%, 0.07%** |
| **solid 16384** | **16384** | **130** | **1375.50 (1369.1–1406.2)** | **438.04 (434.4–442.8)** | **3573.0** | **1391.8** | **+68.3, +68.8, +67.8** | **+68.3%** | **0.46%** | **1.0%** | **+934.67** | **962.62** | **962.12** | **1342.0/1688.0** | **+0.03%, 0.00%** |
| clipped 128 | 79 | 1 | 35.42 (32.9–36.2) | 29.79 (27.3–30.0) | 63.8 | 51.4 | +17.4, +16.9, +15.9 | +16.9% | 0.50% | 1.5% | +5.62 | 162.79 | 162.83 | 163.6/163.6 | -0.03%, 0.00% |
| clipped 1024 | 638 | 6 | 86.46 (86.1–91.1) | 46.46 (46.3–47.1) | 133.9 | 96.2 | +48.3, +46.2, +46.3 | +46.3% | 0.06% | 2.1% | +40.00 | 178.79 | 178.75 | 179.6/179.5 | +0.00%, 0.02% |
| clipped 4096 | 2553 | 21 | 269.46 (267.0–274.4) | 104.25 (102.8–106.9) | 367.9 | 202.8 | +61.0, +61.0, +61.9 | +61.0% | 0.08% | 0.9% | +166.67 | 236.54 | 236.38 | 237.3/237.8 | +0.09%, 0.02% |
| clipped 16384 | 10213 | 81 | 1026.96 (997.9–1043.0) | 338.50 (322.7–339.7) | 1878.1 | 527.1 | +66.9, +67.5, +67.7 | +67.5% | 0.12% | 0.7% | +687.29 | 631.50 | 631.25 | 635.8/636.2 | +0.00%, 0.00% |
| culled 16384 | 0 | 0 | 303.92 (301.0–304.9) | 100.21 (98.5–104.2) | 431.0 | 149.0 | +65.8, +67.0, +67.3 | +67.0% | 0.27% | 1.5% | +202.58 | 22.21 | 22.21 | 23.3/22.6 | +0.19%, 0.00% |

### Comparison — Variant 1 (Scalar, earlier trial)

- Complete log: `.raven/packing-bench-v1.log` (exit 0)
- CSV paths: `.raven/quad-pair.wwqml5p6/pair-{0,1,2}.csv`
- Summary: `solid 1024/4096/16384` median CPU savings `+21.3% / +36.6% / +36.6%`, `clipped 128/1024/4096/16384` `+1.8% / +22.0% / +30.1% / +40.5%`, `culled 16384` `+73.3%`. Variant 2 outperforms Variant 1 substantially on all visible workloads by eliminating per-quad software `_math::modf_f64` calls via hardware `frintp.2d`.

### Decision Rule Evaluation (Final Post-Fix Variant 2)

- **`solid 1024`**: positive in all 3 runs (`+51.0%, +52.8%, +44.8%`), median `+51.0%` > `2 × MAD` (`3.52%`) and > `0.5 × spread` (`4.0%`), `+56.29 µs` saved, CPU p95 `167.2 -> 101.3 µs`.
- **`solid 4096`**: positive in all 3 runs (`+63.4%, +64.4%, +62.3%`), median `+63.4%` > `2 × MAD` (`1.94%`) and > `0.5 × spread` (`1.05%`), `+228.96 µs` saved, CPU p95 `671.0 -> 214.2 µs`.
- **`solid 16384`**: positive in all 3 runs (`+68.3%, +68.8%, +67.8%`), median `+68.3%` > `2 × MAD` (`0.92%`) and > `0.5 × spread` (`0.50%`), `+934.67 µs` saved, CPU p95 `3573.0 -> 1391.8 µs`.
- **Clipped & culled controls**: positive in every run across all 5 control scenes (`clipped 128/1024/4096/16384` median `+16.9% / +46.3% / +61.0% / +67.5%`, `culled 16384` median `+67.0%`, MAD `<= 0.50%`, spread `<= 2.1%`); zero slowdowns.
- **Small scenes (`solid 0/1/32/126/127/128`)**: `solid 0/1` are within `±0.21 µs` fixed Metal pass overhead; `solid 32..128` are positive in all 3 runs (`+4.9%` to `+19.7%`).
- **GPU times & readback**: GPU medians match within `±0.19%` on every scene (no GPU regression; identical command stream, draws, bytes, and BGRA8Unorm pixels). Note: three runs provide a descriptive spread on standalone encoding latency rather than a statistical guarantee, and do not measure borrowed-only or end-to-end window latency. Coordinator independent confirmation and full-suite checks remain next.
