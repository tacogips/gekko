# CPU quad packing: implementation

The default is variant 2 after differential tests, Lean audits, inspection of
the optimized arm64 instructions and paired measurements against ca6d94b.
The final review and the detailed test matrix are in [packing-review.md](packing-review.md)
and [packing-tests.md](packing-tests.md).

## What changed (metal/ only)

| File | Change |
| --- | --- |
| `pack.odin` (new) | `Pack_Target`, `pack_target`, three variants of per-quad packing, `pack_quad` dispatcher, `QUAD_PACK_VARIANT :: #config(GEKKO_QUAD_PACK, 2)`. |
| `renderer.odin` | `emit_quads` builds one `Pack_Target`, binds the pipeline, then repeatedly calls `pack_visible_prefix` on the unconsumed input. Flush, cap 127, stats, public signatures unchanged. |
| `pack_test.odin` (new) | CPU differential and device differential tests. |
| `Batch.lean`, `Geometry.lean` | New lemmas, existing ones untouched. |

`geometry.odin`, the shader and every existing test are unchanged.

## Bounded batches

The kernel consumes the source until the last free slot is filled or input
runs out. It writes directly to the 127-record stack array. A nonempty result
is submitted immediately. With no visible quads the kernel consumes the
entire slice without submitting a draw. Even variant 0 now short-circuits an
invalid target inside the kernel after pipeline binding.

`prefix_correct` and `prefix_resume` in Batch.lean prove the visible prefix,
remaining sequence and progress for nonempty input and positive capacity.
`prefix_test.odin` exercises exact fill, zero capacity, untouched slots,
invalid targets and bitwise agreement with the scalar oracle.

## Variants

- **0 (reference):** `quad_pixel_box` + `ndc_x`/`ndc_y`, same per-quad target
  check as the baseline. Behavior and codegen should match the baseline apart from
  iterating by pointer.
- **1 (scalar candidate):** target predicate computed once per borrow, after the bind.
  Per quad: ordered early rejects (`!(a>0)`, nonpositive widths/heights), color range,
  finiteness of the eight rectangle fields, each far edge summed once and checked
  finite before clipping, then the reference `max`/`min` expressions, `lower >= upper`
  rejection before division, the reference `ceil(((e / L) * f64(N)) - 0.5)` with the
  `!(v>0)`/`v>N` guards, and cached `f32(w)`, `f32(h)`. Rejects after the early block
  are the same checks as `quad_pixel_box`, so acceptance is identical.
- **2 (SIMD candidate):** variant 1 with the x/y edge maps as `#simd[2]f64` lanes
  ([left,top], [right,bottom]) and the four NDC values as one `#simd[4]f32`
  ([left,right,top,bottom]); x lanes use `v - 1`, y lanes `1 - v`. Per-lane operation
  order is the scalar one; no reciprocal, no fast math. Lane extraction uses
  `simd.extract`; the integer clamp stays scalar so no out-of-range float-to-int
  conversion happens.

Select a candidate with `-define:GEKKO_QUAD_PACK=1` (or `2`). `bench/quads/paired.py` does
not pass it, so the coordinator must add the define to the `odin build` line (the define is
global, it reaches `metal`) or change the default in `pack.odin` per trial. The baseline
copy is unaffected (it only copies three files from git).

Not done: no per-frame allocation, global mutable state, GPU wait or new dependency.
`Quad_Constants` stays 32 bytes; every hit writes all 32 bytes before `count` advances.

## Review notes addressed

1. Pixel box exposure: `pack_box_*` return `Pixel_Box`, so tests compare integer edges
   before f32 narrowing (including a 33,554,433-pixel CPU-only target).
2. Bind test with a distinguishable prior pipeline: **not implemented** (needs a second
   pipeline built from modified shader source that I could not compile or run).
   Bind-before-return is preserved structurally; `pack_gpu_invalid_extent_draws_nothing`
   covers invalid extents with equal readbacks and zero stats. Still open.
3. MAD degeneracy at n=3: handled in the evaluation rule below; no data exists yet.

## Tests (pack_test.odin)

- `pack_cpu_fuzz_matches_oracle`, `pack_cpu_random_bits_match_oracle`,
  `pack_cpu_special_fields`, `pack_cpu_center_ties`: visibility, integer edges and all 32
  record bytes (bitwise) of variants 1, 2 and the production `pack_quad`, versus
  `quad_pixel_box`/`ndc_x`/`ndc_y`/`q.rgba`; input unchanged bitwise; a miss leaves the
  slot untouched. Fixed seeds are printed with input bits on failure. Covers NaN, ±inf,
  ±0, subnormals, extreme finite values, sum overflow hidden by a small clip,
  cancellation, colors just outside [0,1], smallest positive alpha, `-0` red, invalid
  targets on each axis, exact scaled centers and ±1 ulp, slivers, odd scales, 1×1.
- `pack_gpu_matches_frozen_reference`: real `emit_quads` vs. a verbatim copy of the
  baseline loop on the same device, counts 0,1,2,126,127,128,253,254,255,381,382,398,1000
  with misses throughout, three target sizes, two clears (transparent and opaque), a
  restricted scissor in some cases, two borrows in some cases, seeded additive stats and
  nil stats; every BGRA byte (padding excluded) and the counters must be identical.
- Existing `batch_*`, `geometry_*`, `gpu_*`, `lifecycle_*` tests are unchanged and
  exercise whichever variant is selected.
- Limits: the CPU tests do not exercise batch flushes; the GPU test does. Debug and
  speed runs of the SIMD codegen are the coordinator's to inspect (`otool -tv` on the
  speed build for `fdiv.2d`, `frintp.2d`, and no fused multiply-add in the edge maps).

## Lean

`Batch.lean`: `gate`/`early`/`candRun`/`refItems`, `run_none_list`, `early_eq`,
`cand_eq_ref` (hoisted pass predicate plus early rejects give the reference `run` state
from any initial state, including the all-miss case), `candidate_batching_correct`
(composition with `batching_correct`), `early_and_full`, `predicate_decomposition`
(Boolean cases), `paired_edges_scalar` (lane pairing and interleave equals scalar L,T,R,B
for arbitrary axis functions), `ndc_lanes_scalar`. `Geometry.lean`: `span_empty`,
`collapse_iff_empty`. These are sequence and structure facts only; they say nothing about
IEEE-754 arithmetic, code generation, Metal copies or blending. **Not yet type-checked.**
Likely trouble spots if the checker complains: `early_eq` (`unfold`/`cases h :`),
`cand_eq_ref` `show` steps, `ndc_lanes_scalar` (`rfl` vs `simp`).

## Final verification

The cold path for dimensions above 2^53 uses the private, non-inlined
`pack_record_wide` helper for all three variants. Separating this code
prevents the optimizer from narrowing a rounded double in the hot loop.
The regression test exercises both axes using a loop shaped like
`emit_quads`. The public API remains unchanged.

A separate run of `mise run test` passed. The coordinator reran
`bench/quads/paired.py` against ca6d94b with unchanged renderer and test
sources. The table shows the median of three paired changes in median
latency on this machine. Positive savings indicate less CPU time.

| Solid quads | CPU encoding time saved | Change in GPU time |
| ---: | ---: | ---: |
| 1,024 | 54.21% | 0.00% |
| 4,096 | 63.34% | 0.00% |
| 16,384 | 68.62% | +0.03% |

The 16,384-quad GPU measurements ranged from a 0.09% reduction to
a 1.81% increase. These measurements cover the standalone encoding
benchmark. They do not predict application frame rate.
