# Fused composite pass: implementation record

Implements `text/composite-design.md`. macOS, Odin dev-2026-12. No window,
shader, layout or consumer changes. See [test results](composite-tests.md).

## What changed

| File | Change |
| --- | --- |
| `metal/renderer.odin` | New public `emit_quads(r, enc, logical_size, pixels, quads, stats)`: the quad loop moved out of `encode_quads_stats` unchanged (pipeline bind, 127-record stack batch, `flush_quad_batch`). `encode_quads_stats` keeps its validation, error strings, stats zeroing, Clear/Store setup, viewport and `endEncoding`, then calls `emit_quads`. |
| `text/painter.odin` | `encode` now calls two new package-private helpers, `preflight_draws` (read-only per-draw validation, returns visible count) and `emit_sprites` (the sprite loop, moved unchanged). `encode` keeps its signature, check order, error mapping and "no pass when nothing is visible". |
| `text/composite.odin` | New `encode_composite` with the signature from the design. |
| `text/composite_test.odin` | Differential readback, known pixels, allocation count, atomicity tests. |
| `text/gpu_test.odin` | Shared helpers (`Image`, `px`, `Fixture`, `FULL_CLIP`, `LW`, `LH`, `FG`, `cpu_model`, `expect_matches_model`, `align_up_test`) lost `file` privacy. The blit/readback tail of `render` became `blit_and_read`, used by both the old and new tests. Test behavior is unchanged. |
| `text/Composite.lean` | Order and clipping proofs. |
| `text/bench/main.odin` | Optional A/B benchmark, separate `main` package. |

## Decisions

1. **One loop each, borrowed encoder.** `emit_quads` (metal, public because it
   crosses the package boundary) and `emit_sprites` (text, private) never open,
   end, release or return the encoder. `emit_quads` takes `stats` additively and
   composite passes nil; only the standalone wrapper zeroes it. Each emitter
   rebinds its own pipeline; the sprite emitter sets pipeline, scissor, vertex
   and fragment bytes and texture for every visible draw, so dirty quad
   bindings are harmless. The quad loop runs first, so it sees the default full
   scissor.
2. **Prevalidate everything, then mutate.** `encode_composite` checks, in this
   order: painter/renderer readiness and both pipelines (`.Not_Ready`); nil
   `cmd`/`rpd` (`.Bad_Input`); attachment-zero texture presence (`.Bad_Input`);
   command and texture device, BGRA8Unorm, one sample, RenderTarget usage, 2D
   type, level/slice/depth plane zero, no resolve texture, no other color
   attachment, no depth or stencil (`.Metal`); `scale_for_target` and finite
   clear (`.Bad_Input`); then every draw through `preflight_draws`. Only after
   all of that does it save and set load/store/clear and create the encoder.
   Any earlier error leaves descriptor, command buffer and target untouched.
3. **Strict sprite checks only for composite.** `preflight_draws` takes
   `strict_target`. Non-nil adds, before `plan_draw`: offset and dimension bounds
   (`MAX_BITMAP_OFFSET`, `MAX_BITMAP_DIM`), the textureless form only when both
   dimensions are zero, texture is not the render target, texture extents equal
   the record, BGRA8Unorm, one sample, 2D, `ShaderRead` usage. These are
   `.Bad_Input` (inconsistent record, sampling the target) or `.Metal`
   (incompatible texture). The standalone `encode` passes nil and keeps exactly
   its previous checks, so its behavior is unchanged.
4. **Nil encoder is the only post-mutation failure.** The previous load action,
   store action and clear color are restored and `.Metal` returned; a nil
   encoder is never ended. On success the configured Clear/Store/clear values
   stay on the descriptor, like `encode_quads`.
5. **Scoped end.** `defer enc->endEncoding()` runs after the encoder exists, so
   the encoder is ended before return and the caller may append a blit. The
   autorelease pool is scoped at the top of the procedure after the cheap nil
   checks.
6. **Clear always.** Load action is Clear even when both slices are empty or
   nothing survives clipping. A skipped quad never cancels the clear; a rejected
   draw anywhere cancels the whole call.
7. **Skip semantics preserved.** Malformed quads are still silent skips inside
   `quad_pixel_box`; malformed draws are errors (as in `encode`), including
   draws that would be fully clipped.
8. **Pass split.** Sprites are emitted only when the preflight counted a visible
   draw. Placement is recomputed with the same snapshot in `emit_sprites`; the
   result is deterministic because inputs are borrowed stable.
9. **Shared target checks.** Composite and `encode` do not share a checker
   because the error mapping differs (`.Bad_Input` for a missing texture versus
   target parameter, extra descriptor checks). Sharing is limited to
   `preflight_draws`, `emit_sprites`, `emit_quads` and the existing helpers.

## Tests (`text/composite_test.odin`)

- `composite_matches_two_pass`: at 1x (160x64) and 2x (320x128) with fresh
  CoreText fixtures, compares every BGRA byte of the two-pass reference
  (`metal.encode_quads` then `encode`) against the composite on independent
  private targets; on mismatch reports the first coordinate, channel, both
  values and the maximum delta. Quad counts 0, 1, 127, 128, 255 (skipped
  records of four kinds interspersed, differently colored translucent overlaps)
  × transparent and opaque clear × three draw sets (nine overlapping draws with
  fractional clips, negative origin, half-pixel tie, small then larger clip,
  sub-pixel clip, empty sprite and fully clipped text; none; only inert draws).
  Also all-quads-skipped, order reversal of quads and of draws (overlap pixels
  must change, each order still equal to its reference), and a single clipped
  draw checked for zero changed pixels outside the clip.
- `composite_known_pixels_and_cpu_model`: independent known pixels for an opaque
  quad over an opaque clear (edge pixels included), the existing CPU
  source-over model for fused sprites, and an empty composite clearing stale
  contents to a uniform color.
- `composite_makes_no_odin_allocations`: a counting allocator installed only
  around `encode_composite` (255 quads, nine draws) must see zero calls; then a
  blit is appended to the same command buffer and completion is required.
- `composite_rejects_without_touching_target`: a nonuniform sentinel is seeded
  through the quad pass. Each failing call gets a descriptor with Load,
  DontCare and a marker clear color; afterwards the error, texture binding,
  actions and clear color must be unchanged, and a blit appended to the same
  command buffer must read back the exact sentinel. Failing draw is third after
  two valid ones, with 130 visible quads: stale scale, zeroed sprite, nil
  sprite, NaN baseline, 1e300 and 2e9 baselines, NaN clip, non-finite clip far
  edge, foreign device identity, inconsistent size, sprite sampling the target.
  Also NaN and infinite clear, zero/NaN/negative logical size, zero painter,
  nil painter, nil command buffer, nil descriptor, missing texture. RGBA8 and
  non-render-target textures are checked for the error and descriptor only,
  because the renderer cannot seed them. A valid composite afterwards succeeds.

Not exercised: a genuinely different Metal device (only a fake device identity
on the sprite record; the command-buffer and texture device checks need a second
GPU), rasterization rate maps and nil-encoder failure. These paths are covered by reading only.
"One encoder and one deferred end" is reviewed from the call graph: the only
`renderCommandEncoderWithDescriptor` in `encode_composite` is followed
immediately by the deferred `endEncoding`.

## Proof (`text/Composite.lean`)

Imports `metal/Batch.lean` (resolved from the repository root) and uses
`batching_correct`. Proves: the trace equals visible quads then visible
sprites (`composite_trace`), the split positions (`trace_split`), the fused fold
equals the two successive folds for any updates and empty groups
(`fused_eq_two_pass`), the three-way scissor membership (`scissor_has`), empty
and disjoint intersections admit no pixel, texel `(x - ox, y - oy)` is in
bounds with the unchanged origin, monotonicity in the clip, and that pixels
outside the clip are untouched (`clip_outside_untouched`). Floating-point
rounding, shader execution and attachment precision remain device-test
obligations. Tactics are `rw`, `simp`, `omega` with `first` fallbacks for lemma
names (`List.take_left'`, `List.drop_left'`, `List.foldl_map`); these are the
most likely places to need a small fix on first compile.

## Benchmark (`text/bench/main.odin`)

```
odin build text/bench -o:speed -out:.raven/composite-bench
.raven/composite-bench [--scale 1|2] [--quads N] [--draws N] [--pairs N] [--warmup N]
```

Defaults: scale 2 (1600x1200 target), 255 translucent quads, 24 sprite draws
(three fixtures, some clipped), 30 warmup pairs, 200 measured pairs. Each pair
runs both modes on the same queue and target in alternating AB/BA order, one
command buffer per sample, committed and awaited inside the harness. CPU encode
time brackets encoding only; GPU time is `GPUEndTime - GPUStartTime`. Missing or
non-increasing timestamps and incomplete buffers are counted and reported.
Output: device, dimensions, scale, input counts, then n, median, p95, min, max
for each mode and for the paired fused-minus-two-pass delta, for GPU (ms) and
CPU (us). Exit status is nonzero if any sample is incomplete or no pair is
timed.
Run `mise run bench:composite` to compare the two workloads below.

## Measurements

Apple M4, 1600×1200, 2×, 60 sprites, 20 warmup and 181 measured pairs per scene.
Median times in microseconds with the two-pass baseline first.

| Translucent quads | CPU split | CPU fused | GPU split | GPU fused |
| ---: | ---: | ---: | ---: | ---: |
| 8 | 105.0 | 91.1 | 468.3 | 357.9 |
| 255 | 155.0 | 143.0 | 4113.8 | 4046.4 |

Every command completed and supplied valid timestamps. The heavy overlap case
varied substantially. In a separate 61-pair trial with 255 quads and 24 sprites
the GPU medians were 2830 and 3301 µs respectively. The median paired change
was −32 µs. Treat GPU performance at high overdraw as inconclusive.
