# CPU Quad Packing Design Review

## Verdict

**APPROVED** (with 3 Low non-blocking implementation notes).

`metal/packing-design.md` satisfies all design-review gates across real callers, paint ordering, finite/overflow checks, IEEE-754 arithmetic and arm64 SIMD constraints, Lean proof obligations, CPU/GPU test scope, benchmark methodology, and Metal GPU lifetimes. No blocking correctness, API, lifetime, or verification defects were found.

## Scope & Independent Verification

Reviewed `metal/packing-design.md` against `AGENTS.md`, `metal/design.md`, `metal/batching.md`, `metal/batch-tests.md`, `metal/batch-review.md`, `metal/Geometry.lean`, `metal/Batch.lean`, `metal/renderer.odin`, `metal/geometry.odin`, `metal/shaders.metal`, `metal/*_test.odin`, `bench/quads/main.odin`, `bench/quads/paired.py`, `mise.toml`, and all downstream callers (`metal/demo/main.odin`, `bridge/demo/main.odin`, `window/demo/main.odin`, `text/composite.odin`, `text/interleave_test.odin`, `text/bench_interleave/main.odin`, `text/painter.odin`, `paths/gpu_test.odin`). Confirmed `.raven/quad-pack-check.log` is not present and verified that `metal/renderer.odin`, `metal/geometry.odin`, and `metal/shaders.metal` match baseline commit `ca6d94b32d09d98da66b5eeb4b89c0aa26f8a068`.

Independent foreground checks executed from `.` (Odin `dev-2026-12-nightly:709b1cf`):

| Foreground command | Final exit | Complete log from checkout root | Result |
| --- | ---: | --- | --- |
| `.raven/raven lean prove metal/Geometry.lean` | 0 | `.raven/packing-design-review-Geometry.log` | `axiom audit ok: metal/Geometry.lean (16 declarations, 15 theorems, only propext/Classical.choice/Quot.sound)` |
| `.raven/raven lean prove metal/Batch.lean` | 0 | `.raven/packing-design-review-Batch.log` | `axiom audit ok: metal/Batch.lean (72 declarations, 34 theorems, only propext/Classical.choice/Quot.sound)` |
| `odin check metal -vet -no-entry-point` | 0 | `.raven/packing-design-review-check.log` | Clean (no warnings or errors) |

Also verified that the design step's recorded logs `.raven/packing-design-27-Geometry.log` and `.raven/packing-design-27-Batch.log` exist with exit status 0.

## Gate-by-Gate Audit

### 1. Real Callers — Pass
- **Standalone wrappers (`encode_quads`, `encode_quads_stats`):** Preserves signatures, default clear `{0, 0, 0, 1}`, pre-validation `stats^ = {}`, full validation precedence and static error strings, single texture-dimension snapshot, Clear/Store even on zero hits, full viewport, and single `endEncoding()`. Compatible with `metal/demo`, `bridge/demo`, `window/demo`, `bench/quads`, and all `metal/` and `text/` tests.
- **Borrowed encoder (`emit_quads`):** Covers `encode_quads_stats`, `text/composite.odin` (`encode_composite`), `text/interleave_test.odin`, `text/bench_interleave/main.odin`, and `paths/gpu_test.odin`. Preserves exact guard order: returns before binding only when `len(quads) == 0 || r == nil || enc == nil || r.pipeline == nil`; binds `r.pipeline` once before returning on invalid `logical_size`/`pixels` or all-miss slices; leaves viewport and caller scissor untouched; leaves quad bindings dirty; flushes its own tail before return; uses additive `stats`; never opens, ends, retains, or releases `enc`, or changes pass load/store/submission.
- **Public geometry helpers:** Leaves `geometry.odin` (`quad_pixel_box`, `edge_to_pixel`, `ndc_x`, `ndc_y`, `rect_valid`, `color_valid`) intact for `text/painter.odin`, `text/gpu_test.odin`, and as an independent scalar oracle.
- **Scope:** Confined to `metal/` and `.raven/`; no changes to `shaders.metal`, `bench/`, `mise.toml`, dependencies, or other renderers.

### 2. Ordering & Batching — Pass
- Preserves strict paint order with duplicates, no sorting, no occlusion culling, and no color grouping.
- Misses consume no slot and never flush; hits populate all 32 bytes of `batch[count]` before incrementing `count`, flush immediately at `127` (`4,064 < 4,096` B), reset `count = 0`, and flush a nonempty tail once per `emit_quads` call.
- Retains 4-vertex triangle strip (TL/TR/BL/BR), base vertex 0, base instance 0, additive source-over blending, and `((V + 126) / 127, V, 32V)` per-call stats increments summed across borrows.
- `Batch.lean` extension plan covers hoisted pass-predicate equivalence (including all-`none` vs. immediate return from any initial state), early-rejection implication and Boolean predicate decomposition, paired-edge componentwise projection/interleaving equivalence, and composition with `batching_correct`, audited via `.raven/raven lean prove` without `sorry` or extra axioms.

### 3. Finite & Overflow Checks — Pass
- Hoisted target predicate (`finite(lw) && finite(lh) && lw > 0 && lh > 0 && w > 0 && h > 0`) matches `geometry.odin:69` and runs strictly after `setRenderPipelineState`.
- Early rejection of `±0` alpha and nonpositive extents uses ordered comparisons (`!(v > 0)`) so `NaN` and negative values cannot slip through, and every short-circuit strictly implies `quad_pixel_box` rejection.
- Every survivor checks all 4 `f32` channels in `[0, 1]` (accepting `-0.0` RGB and rejecting `NaN`/`±Inf`/out-of-range and `±0.0` alpha), all 8 `f64` rectangle fields finite, positive widths/heights, and all 4 far-edge sums `origin + extent` finite **before** clamping to `lw`/`lh` so sum overflow is never rescued by clipping.

### 4. Arithmetic & Value-Preserving SIMD — Pass
- Caches `f64(w), f64(h)` and `f32(w), f32(h)` independently from `int` (preventing double rounding via `f32(f64(w))`) and forbids cached reciprocals/ratios, reassociation, fast math, and unintended FMA contraction.
- Preserves exact per-lane operation order: `max(bounds.origin, clip.origin, 0)`, `min(bounds.far, clip.far, L)`, `lower >= upper` rejection before division (catching positive width lost to rounding), `v = ceil(((e / L) * f64(N)) - 0.5)` with `0` if `!(v > 0)`, `N` if `v > f64(N)`, else `int(v)`, and pixel collapse rejection `left >= right || top >= bottom`.
- Preserves NDC formulas `(2 * f32(p)) / f32(w) - 1` and `1 - (2 * f32(p)) / f32(h)` and straight RGBA bit-for-bit copy (including `-0.0` RGB).
- Pairing `[left, right]` and `[top, bottom]` separately for NDC keeps subtraction direction fixed (avoiding `-(1 - 1) = -0.0` vs. `1 - 1 = +0.0` at exact midpoints).
- Pairing X/Y in 2×`f64` lanes (`#simd[2]f64`) preserves exact per-lane order (`fdiv.2d`, `fmul.2d`, `fsub.2d`, `simd.ceil` -> `frintp.2d` verified available in Odin `core:simd`). Correctly mandates alignment-safe loads (`Quad` is 8-byte aligned, not 16-byte aligned) and speed-build arm64 instruction inspection.

### 5. Test Scope & Benchmark Methodology — Pass
- Retains all existing tests and requires both `odin test metal -vet -debug` and `odin test metal -vet -o:speed` with distinct `-out:` paths under `.raven/`.
- CPU differential testing against unchanged `quad_pixel_box`, `ndc_x`, `ndc_y`, and original color covers visibility, pre-narrowing integer edges, and all 32 live record bytes across fixed seeds, random bit patterns, and constructed corner cases (NaN, `±Inf`, `±0`, subnormals, sum overflow hidden by clip, cancellation, out-of-range colors, smallest positive alpha, invalid dimensions on each axis, exact half-centers and adjacent ULPs, slivers, odd scales, CPU-only sizes near `f32` precision loss, batch boundaries `0..398` with injected misses, stale tails, unchanged input).
- GPU differential readback compares a frozen test-only scalar reference loop against the real candidate on the same device with zero BGRA8Unorm byte differences (excluding row padding), covering both wrappers, opaque/transparent clears, repeated borrowed `emit_quads` calls with seeded additive and nil stats, restricted scissor, intervening state changes/draws, empty vs. nonempty rejected pipeline-bind checks, invalid extents, nil guards, and standalone failure resets.
- Benchmark protocol matches `bench/quads/paired.py` and `bench/quads/main.odin` (`mise run bench:quad-pair`, 3 runs × 28 rows, 14 scenes, modes 0/1, `MTL_DEBUG_LAYER=0`, `-o:speed`, CPU+GPU median/p95, conservative negative-result handling, coordinator confirmation).

### 6. GPU Lifetimes — Pass
- Stack-local `[127]Quad_Constants = ---` (`#align(16)`, 32 B stride, zero padding, 4,064 < 4,096 B) is initialized across all 32 bytes per hit before `count` advances and synchronously copied by Metal during `setVertexBytes` prior to reuse.
- Zero per-frame heap allocation, mutable globals, persistent in-flight GPU buffers, or production GPU waits.
- `encode_quads_stats` retains `NS.scoped_autoreleasepool()` and single `enc->endEncoding()`; `emit_quads` never retains `quads`/`stats` pointers or alters encoder lifetime.

## Non-Blocking Implementation Notes (Low)

1. **Private helper signature for pre-narrowing edge checks (`packing-design.md:15-17, 130-132`):** Lines 15-17 describe the private packing helper as returning only visibility while writing `Quad_Constants`, whereas line 132 requires comparing integer pixel edges *before* `f32` narrowing (critical at CPU-only sizes around `2^24` where adjacent integers narrow identically). Return `(box: Pixel_Box, visible: bool)` from the private packing helper (ignoring `box` in `emit_quads`, dead-code-eliminated under `-o:speed`) or factor a private testable pixel-box helper called by the packer so tests check exact integer edges directly.
2. **Invalid-dimension bind test case (`packing-design.md:26, 150-152`):** In the distinguishable-prior-pipeline device test for `emit_quads`, explicitly exercise all three zero-draw cases: (a) empty `quads` (prior pipeline stays bound), (b) nonempty all-rejected `quads` with valid dimensions (`r.pipeline` is bound), and (c) nonempty `quads` with invalid `logical_size` or `pixels` (`r.pipeline` is still bound before returning, directly verifying the hoisted check executes after the bind). Ensure temporary Metal/Foundation objects created for the test-only prior pipeline are released cleanly.
3. **`n = 3` MAD degeneracy in the noise rule (`packing-design.md:174-185`):** For three sorted savings `s1 <= s2 <= s3`, `MAD = min(s2 - s1, s3 - s2)` collapses to `0` whenever any two runs match and ignores the farther outlier (e.g., `(+0.1%, +0.1%, +2.0%)` has `MAD = 0` so `median > 2 * MAD` trivially holds despite a 1.9% spread and sub-noise median). When evaluating the three `bench:quad-pair` runs, check the median against full min–max spread / half-range and absolute microsecond deltas in addition to `2 * MAD`, and treat sub-noise or high-spread deltas as inconclusive.
