# Metal test record

Run `mise run test:metal` with a Metal device and initialized submodules.

## Contract tests (ported from design.md "Verification plan")

| Plan item | Test | File |
| --- | --- | --- |
| 1 empty/disjoint clips, touching edges, negative origin, nonfinite, overflow, center ties, independent X/Y scales, brute-force pixel-center comparison | `geometry_empty_and_disjoint`, `geometry_touching_edges`, `geometry_negative_and_invalid`, `geometry_center_ties`, `geometry_matches_center_membership`, `geometry_ndc` | `geometry_test.odin` (existing) |
| 3, 4 offscreen private BGRA8 target, blit to shared buffer, wait, require Completed; 8x6 pt / 16x12 px red+blue scene, reversed order, 1x, odd 13x7 target, empty list, translucent clear | `gpu_offscreen_readback` | `gpu_test.odin` (existing) |
| 2 demo builds without running | build only, no test | `demo/main.odin` |

## Added in this step

Boundary (`geometry_boundary_test.odin`):
- `boundary_edge_to_pixel`: exact tie at 0.25 pt, clamping below 0 and above N, NaN maps to 0.
- `boundary_full_and_oversized`: quad == viewport gives the full pixel box; ±1e300 finite extents clip to the viewport; 7.75 covers the last pixel center at 2× and 7.875 misses it; quads touching or beyond each viewport side draw nothing.
- `boundary_subpixel_and_one_pixel`: sliver with no pixel center is dropped; sliver with one center yields one pixel; 1x1 target; subnormal extent.
- `boundary_color_and_extent_validation`: channels exactly 0 and 1 valid, tiny positive alpha is not a no-op, -0.001 / 1.0000001 / inf rejected; NaN, inf and negative logical or pixel extents rejected; invalid clip rejects the quad.
- `boundary_ndc_monotonic_and_bounded`: endpoints exactly -1/1, strictly monotone for odd and even sizes.

Differential (against independent models):
- `differential_tiling_covers_each_pixel_once`: a 4x2 dyadic partition of the viewport covers every pixel exactly once at 7 target sizes (including 13x5, 3x100, 1x1). Detects gaps and double-blending on shared edges.
- `differential_clip_symmetry_and_preintersection`: `bounds`/`clip` swap and pre-intersecting into bounds with a loose clip give identical boxes.
- `differential_translation_invariance`: a 2 pt shift moves the box by exactly 4 px at 2x.
- `gpu_matches_cpu_model` (`gpu_test.odin`): every pixel of the GPU readback equals a CPU model (`quad_pixel_box` + source-over, tolerance 2/255) for four quads (opaque, two translucent, one sliver) at 16x12, 8x6, 11x7, 13x5 and 1x1.

## Verification

All 17 tests passed, including offscreen GPU readback, comparison against
a CPU reference and renderer lifecycle validation. The Lean audit passed
for the integer interval and ordered filtering model. Run `mise run test:metal`.

The coordinator also ran the demo with `--smoke`. The first 1600×1200 frame
completed on the GPU, then a 1280×960 frame completed after resize. The
window closed and the process exited with status 0. Display switching and
minimize/restore have not been tested.
