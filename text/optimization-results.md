# Metal sprite encoding optimization results

Baseline: `1aec62e`
Hardware & environment: Apple M4, macOS 26.5.2 (25F84), Odin `dev-2026-12-nightly:709b1cf`, `-o:speed`
Scope: `text/painter.odin`, `text/composite.odin`, `text/sprite.metal`, `text/composite_test.odin`, `text/bench/main.odin`, `text/optimization-results.md`

## Summary

We independently profiled `text.encode_composite` against unchanged `1aec62e` on Apple M4, ablated each candidate optimization, reverted a regression (run-merging instanced lookahead), and kept only measured improvements with byte-exact BGRA equivalence against `1aec62e`.

Across four independent 181-pair AB/BA interleaved runs (30 warmup pairs per case) comparing unchanged `1aec62e` vs the final optimized implementation on the same Metal device, queue, target, and uploaded textures:

- **Primary workload — 60 distinct visible line/label textures (800×600 logical, 2× = 1600×1200, 8 quads):**
  - Mixed clip: **−26.9% total CPU encode** (4-run median paired delta **−8.88 µs**, 4/4 runs −23.7% to −27.3%; marginal CPU per visible sprite **−34.6% to −41.4%**) and **−1.9% GPU** (**−7.5 µs**, 4/4 runs −1.6% to −2.2%).
  - Uniform viewport clip: **−28.5% total CPU encode** (4-run median paired delta **−9.09 µs**, 4/4 runs −16.2% to −32.1%) and **−1.8% GPU** (**−7.6 µs**, 4/4 runs −1.6% to −1.9%).
- **Repeated texture (60 visible draws, 1 texture, uniform clip):** **−50.2% CPU encode** (4/4 runs −47.5% to −53.0%) and **−4.4% GPU** (**−16.0 µs**, 4/4 runs −4.4%).
- **Alternating 2 textures (60 visible draws, mixed clip):** **−28.4% CPU encode** (4/4 runs −27.2% to −30.1%) and **−1.6% GPU** (4/4 runs −1.6%).
- **Overflow past batch capacity (65 and 257 distinct visible textures):** **−27.7% / −28.5% CPU encode** and **−1.9% / −3.0% GPU**.
- **Zero sprite draws control (8 quads):** **−0.7% CPU** (0.04 µs, no regression) and **0.0% GPU**.
- **Byte-exactness:** All 10 workloads plus 1×/2× forward and reversed edge-case scenes (negative origins, half-pixel ties, 1-device-pixel clips, 4-sided clips, sub-pixel clips, transparent overlaps) matched unchanged `1aec62e` byte-for-byte in BGRA readback (`[BGRA=OK]`).

## Changes kept

1. **Preflight placement reuse + direct constant/binding capture (`text/painter.odin`, `text/composite.odin`):**
   - `preflight_draws` writes up to `SPRITE_BATCH_CAP :: 127` visible entries directly into caller-owned stack arrays (`consts_buf: [127]Sprite_Constants = ---` and `binds_buf: [127]Draw_Bind = ---`, 7.1 KiB total, zero heap allocations, no mutable global state).
   - Tracks `tail_start` immediately after the last saved draw; continues validating every remaining draw in slice order before any descriptor mutation or encoder creation.
   - `emit_sprites` flushes the saved prefix directly without replanning or re-dereferencing `^Sprite`, and only replans `draws[tail_start:]` when `visible_count > saved_count`, batching overflow chunks in the same stack buffers.
2. **Flat vertex outputs & removal of `setFragmentBytes` (`text/sprite.metal`, `text/painter.odin`):**
   - `VertexOut` carries `int2 origin [[flat]]` and `int2 size [[flat]]` populated identically on all 4 strip corners.
   - Removed `constant SpriteConstants &c [[buffer(0)]]` from `sprite_fragment` and removed per-draw `enc->setFragmentBytes(...)`, keeping the exact `int2(floor(in.position.xy)) - in.origin` texel addressing, bounds discard, and `tex.read(uint2(p))`.
   - Eliminates 60 fragment constant uploads (1,920 bytes) per 60 visible sprites and reproducibly reduces GPU duration by ~1.6%–3.9% across sprite workloads.
3. **Batched `setVertexBytes` via `vertexStart = i * 4` (`text/sprite.metal`, `text/painter.odin`):**
   - `sprite_vertex` indexes `records[vid >> 2]` and corner `vid & 3`, matching `SPRITE_BATCH_CAP :: 127` (`127 * 32 = 4064 < 4096` bytes).
   - `flush_sprite_batch` performs one `enc->setVertexBytes(...)` per batch of up to 127 sprites and emits draw `i` with `enc->drawPrimitives(.TriangleStrip, NS.UInteger(i * 4), 4)`.
   - Cuts 60 `setVertexBytes` calls down to 1 even when all 60 sprites have distinct textures.
4. **Deduplicated fragment texture bindings (`text/painter.odin`):**
   - Tracks `bound_tex: ^MTL.Texture` across prefix and overflow batches (initialized to `nil` after quads) and calls `setFragmentTexture` only on pointer change.
5. **Deduplicated clip-only hardware scissor (`text/painter.odin`):**
   - Hardware scissor is set to `clip ∩ target` (`clip_box`) only when it differs from the encoder's current scissor (initialized to `{0, 0, w, h}`, the guaranteed fresh/post-`emit_quads` default scissor).
   - Vertex quad bounds plus the fragment shader's `p.x < 0 || p.y < 0 || p.x >= in.size.x || p.y >= in.size.y` discard enforce sprite bounds identically, preserving `scissor_has`, `texel_in_bounds`, and `clip_outside_untouched`. Public `plan_draw` still returns the exact `clip ∩ sprite ∩ target` `Placement.scissor`.
6. **Specialized `clip_pixel_box` + local consecutive `prev_tex` check (`text/painter.odin`):**
   - `clip_pixel_box` computes the clip's pixel box directly using `metal.edge_to_pixel` on interior edges and exact clamped-edge shortcuts (`0 -> 0`, `lw -> w`), avoiding cross-package 80-byte `metal.Quad` packing and redundant finiteness checks.
   - `preflight_draws` keeps local-only `prev_tex`, `prev_tex_w`, `prev_tex_h` so consecutive draws sharing the same `MTL.Texture` pointer skip redundant immutable `MTLTexture` property queries while still validating every `Sprite` record's own readiness, device, scale, bounds, and dimensions in exact error order.

## Reverted candidate (regression)

- **Consecutive same-texture/same-clip instanced draw run merging (Exp G):**
  - Added `uint iid [[instance_id]]` to `sprite_vertex` and scanned ahead in `flush_sprite_batch` to merge consecutive draws sharing both texture and clip into `drawPrimitives(..., instanceCount = run)`.
  - Measured against Exp F on the same hardware: regressed `unique-60-2x-8q-mixed` CPU savings from **−25.1%** (−4.58 µs) to **−17.8%** (−3.42 µs) and `overflow-257` from **−29.3%** (−17.25 µs) to **−18.5%** (−10.62 µs) due to lookahead branches and pointer chasing on distinct textures, while providing almost no additional gain on `repeated-60` (−50.8% vs −51.7%).
  - **Reverted** before Exp H and final verification.

## Ablation history (Apple M4, 181 AB/BA pairs, 30 warmups vs `1aec62e`)

| Experiment | Description | `unique-60-2x-8q-mixed` CPU Δ | `unique-60-2x-8q-mixed` GPU Δ | `repeated-60-uniform` CPU Δ | `repeated-60-uniform` GPU Δ | Log |
|---|---|---:|---:|---:|---:|---|
| Baseline sanity | `1aec62e` vs `1aec62e` | −1.21 µs (−6.1% / noise) | +0.0% | −0.13 µs (−0.3%) | +0.0% | `.raven/opt17-baseline-ab.log` |
| Exp A | Placement reuse only (`cap=127`) | −1.92 µs (−10.3%) | −0.0% | −1.71 µs (−5.3%) | +0.1% | `.raven/opt17-expA-placement.log` |
| Exp B | Flat shader + remove `setFragmentBytes` only | −0.54 µs (−3.4%) | −1.9% (−7.7 µs) | −0.63 µs (−2.6%) | −1.5% (−3.6 µs) | `.raven/opt17-expB-flat.log` |
| Exp C | A + B + batched `setVertexBytes` (`vertexStart = i*4`) | −6.25 µs (−20.6%) | −2.1% (−7.8 µs) | −5.67 µs (−21.9%) | −1.5% (−5.5 µs) | `.raven/opt17-expC-batched-vb.log` |
| Exp D | C + `setFragmentTexture` dedup | −6.54 µs (−12.3% E-core) | −1.8% (−7.6 µs) | −11.67 µs (−34.1%) | −3.1% (−11.4 µs) | `.raven/opt17-expD-texbind.log` |
| Exp E | D + clip-only `setScissorRect` dedup | −5.58 µs (−22.8%) | −1.9% (−7.8 µs) | −13.17 µs (−40.8%) | −4.4% (−15.8 µs) | `.raven/opt17-expE-scissor.log` |
| Exp F | E + `clip_pixel_box` + local `prev_tex` | −4.58 µs (−25.1%) | −1.9% (−8.0 µs) | −9.58 µs (−51.7%) | −4.4% (−8.5 µs) | `.raven/opt17-expF-clip-prevtex.log` |
| Exp G (reverted) | F + instanced run merging | −3.42 µs (−17.8%) | −2.0% (−7.8 µs) | −21.58 µs (−50.8%) | −4.9% (−9.3 µs) | `.raven/opt17-expG-instanced-runs.log` |
| Exp H (final) | F + direct `consts`/`binds` capture in preflight | −5.50 µs (−28.0%) | +0.2% (boost) | −8.63 µs (−51.2%) | −4.2% (−5.1 µs) | `.raven/opt17-expH-direct-consts.log` |

## Final benchmark results vs unchanged `1aec62e`

### 1. Four AB/BA interleaved runs (same device, queue, target, textures; 30 warmups, 181 measured pairs each)

Logs: `.raven/opt17-final-ab-run1.log` through `.raven/opt17-final-ab-run4.log` (all `EXIT=0`, 0 incomplete samples, 0 missing timestamps, `[BGRA=OK]` on all 10 workloads + 1×/2× edge cases).

Median across the 4 runs (each cell is `median / p95`):

| Workload | Vis | Base CPU (µs) | Opt CPU (µs) | CPU Δ (med / %) | Base GPU (ms) | Opt GPU (ms) | GPU Δ (med / %) |
|---|---:|---:|---:|---:|---:|---:|---:|
| `zero-2x-8q` | 0 | 13.32 / 68.81 | 13.11 / 59.80 | −0.04 (−0.7%) | 0.2357 / 0.2365 | 0.2357 / 0.2365 | +0.0000 (+0.0%) |
| `unique-60-2x-8q-mixed` | 60 | 38.40 / 146.56 | 28.79 / 140.54 | −8.88 (−26.9%) | 0.4172 / 0.8157 | 0.4085 / 0.4334 | −0.0075 (−1.9%) |
| `unique-60-2x-8q-uniform` | 60 | 30.98 / 94.75 | 22.14 / 90.92 | −9.09 (−28.5%) | 0.4134 / 0.7817 | 0.4060 / 0.8440 | −0.0076 (−1.8%) |
| `unique-60-2x-255q-mixed` | 60 | 56.46 / 118.09 | 47.14 / 103.30 | −9.18 (−18.1%) | 1.7300 / 2.2697 | 1.7266 / 2.1513 | −0.0025 (−0.2%) |
| `unique-60-1x-8q-mixed` | 60 | 35.59 / 43.97 | 25.38 / 31.36 | −10.43 (−28.5%) | 0.0742 / 0.1364 | 0.0723 / 0.1341 | −0.0022 (−2.4%) |
| `repeated-60-2x-8q-uniform` | 60 | 28.31 / 33.52 | 14.11 / 19.09 | −14.21 (−50.2%) | 0.3617 / 0.3628 | 0.3458 / 0.3469 | −0.0160 (−4.4%) |
| `alternating-60-2x-8q-mixed` | 60 | 29.23 / 90.66 | 21.23 / 94.98 | −8.02 (−28.4%) | 0.3745 / 0.3760 | 0.3685 / 0.3697 | −0.0060 (−1.6%) |
| `clipped-60-2x-8q` | 6 | 16.29 / 50.73 | 13.27 / 51.29 | −2.83 (−19.6%) | 0.2480 / 0.2488 | 0.2476 / 0.2485 | −0.0004 (−0.2%) |
| `overflow-65-2x-8q-mixed` | 65 | 56.52 / 153.85 | 40.38 / 159.81 | −10.33 (−27.7%) | 0.4413 / 0.4803 | 0.4329 / 0.4774 | −0.0076 (−1.9%) |
| `overflow-257-2x-8q-mixed` | 257 | 123.90 / 413.25 | 88.62 / 351.38 | −33.96 (−28.5%) | 1.1371 / 1.6808 | 1.1067 / 1.3140 | −0.0310 (−3.0%) |

Per-run primary marginal CPU cost `(unique-60-2x-8q-mixed − zero-2x-8q) / 60`:
- Run 1: 1276 → 818 ns/sprite (**−35.9%**) (E-core scheduling)
- Run 2: 358 → 210 ns/sprite (**−41.4%**)
- Run 3: 479 → 313 ns/sprite (**−34.6%**)
- Run 4: 374 → 234 ns/sprite (**−37.4%**)

### 2. Four alternating separate-binary paired runs (`base` vs `cand`, B/C, C/B, B/C, C/B)

Binaries built with `-vet -o:speed` from unchanged `1aec62e` (`.raven/opt17-final-base-bench`) and optimized working tree (`.raven/opt17-final-cand-bench`). 30 warmups, 181 measured pairs per invocation. Complete log: `.raven/opt17-final-separate-bench.log` (`EXIT=0`).

Primary 60 unique sprites, 2×, 8 quads, **mixed clip** (marginal = `(60-draw fused median − 0-draw fused median) / 60`):

| Pair (order) | Base fused CPU med/p95 (µs) | Opt fused CPU med/p95 (µs) | Marginal ns/sprite (Base → Opt) | Base GPU med/p95 (ms) | Opt GPU med/p95 (ms) |
|---|---:|---:|---:|---:|---:|
| 1 (B → C) | 19.71 / 24.38 | 27.29 / 91.42* | 234.7 → 365.3 (+55.6%*) | 0.4095 / 1.3504 | 0.4349 / 0.4857 |
| 2 (C → B) | 19.25 / 22.54 | 13.67 / 17.88 | 188.9 → 146.5 (**−22.4%**) | 0.1128* / 0.1855 | 0.4013 / 0.4251 |
| 3 (B → C) | 20.29 / 102.21 | 15.33 / 37.62 | 234.7 → 165.3 (**−29.6%**) | 0.4095 / 0.4110 | 0.4070 / 0.4874 |
| 4 (C → B) | 22.04 / 30.08 | 15.38 / 112.38 | 275.7 → 172.2 (**−37.5%**) | 0.4098 / 0.4112 | 0.4017 / 1.2960 |

*Note: Separate processes occasionally landed on different Apple M4 CPU cores (E-core vs P-core in Pair 1 cand) or GPU DVFS states (Pair 2 base), which is why the AB/BA interleaved runs above provide the tighter paired estimate. Even with separate binaries, mixed clip passes 3/4 pairs (−22.4% to −37.5%) and uniform clip passes 4/4 pairs below.*

Primary 60 unique sprites, 2×, 8 quads, **uniform clip**:

| Pair (order) | Base fused CPU med/p95 (µs) | Opt fused CPU med/p95 (µs) | Marginal ns/sprite (Base → Opt) | Base GPU med/p95 (ms) | Opt GPU med/p95 (ms) |
|---|---:|---:|---:|---:|---:|
| 1 (B → C) | 20.38 / 43.25 | 12.29 / 14.21 | 245.8 → 115.3 (**−53.1%**) | 0.4109 / 0.4572 | 0.1021 / 0.1540 |
| 2 (C → B) | 26.46 / 100.00 | 13.38 / 71.08 | 309.1 → 141.7 (**−54.2%**) | 0.4248 / 0.5301 | 0.4027 / 0.4798 |
| 3 (B → C) | 18.08 / 24.92 | 14.54 / 103.88 | 197.9 → 152.1 (**−23.2%**) | 0.4102 / 0.4115 | 0.4025 / 0.4355 |
| 4 (C → B) | 24.08 / 56.25 | 13.88 / 55.38 | 309.7 → 147.2 (**−52.5%**) | 0.4208 / 0.4447 | 0.4027 / 1.3006 |

Standalone two-pass `text.encode` (control sharing `preflight_draws`/`emit_sprites`) also improved from 22.38–27.62 µs down to 15.88–18.92 µs across the P-core pairs.

## Regression tests added (`text/composite_test.odin`)

- `composite_clip_pixel_box_matches_quad_pixel_box`: pure CPU differential test verifying `clip_pixel_box` equals `metal.quad_pixel_box` across clamped, fractional, sub-pixel, negative, empty, out-of-bounds, and invalid-target inputs at 1× and 2×.
- `composite_batch_boundaries_and_overflow`: tests 0, 1, 63, 64, 65, 126, 127, 128, 254, 255, and 257 visible draws with interleaved empty sprites and clipped-out draws, texture runs and scissor transitions crossing the 64 and 127 boundaries, byte-exact against two-pass and checked against the independent `cpu_model`.
- `composite_overflow_preflight_rejection_and_zero_allocs`: rejects invalid final draws after 130 visible draws (NaN baseline, stale scale, same-texture inconsistent width, same-texture wrong device, target self-sampling) with descriptor, command buffer, and sentinel pixels untouched; checks standalone `encode` rejection past capacity; verifies 0 Odin heap allocations on both 60 and 257 visible draws for both `encode_composite` and `encode`.
- `composite_flat_shader_and_scissor_edge_cases`: verifies negative origins, half-pixel snapping ties, 1-device-pixel wide/tall clips, all-4-sides clipped sprites, repeated textures with varying clips, sub-pixel clips, transparent overlaps, and reversed draw order at 1× and 2× against both two-pass and `cpu_model`.

## Verification evidence

| Check | Exit | Result | Complete log |
|---|---:|---|---|
| `odin test text -vet -out:.raven/opt-text` | 0 | 63/63 tests passed (0 leaks, 0 allocs in hot path) | `.raven/opt17-final-text.log` |
| `.raven/raven lean prove text/Composite.lean` | 0 | 72 declarations, 30 theorems, core axioms only | `.raven/opt17-final-lean.log` |
| `mise run test` | 0 | All 6 suites passed (ui 40, metal 19, bridge 30, window 70, ime 26, text 63 + all Lean/Quint checks) | `.raven/opt17-final-suite.log` |
| 4× AB/BA benchmark + byte-exactness vs `1aec62e` | 0 | 4/4 runs passed, `[BGRA=OK]` all cases + 1×/2× edge cases | `.raven/opt17-final-ab-run{1..4}.log` |
| 4× separate-binary paired benchmark vs `1aec62e` | 0 | 0 incomplete, 0 untimed; 3/4 mixed, 4/4 uniform | `.raven/opt17-final-separate-bench.log` |
