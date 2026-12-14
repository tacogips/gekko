# One Metal pass for backgrounds and CoreText sprites

Design for macOS, Odin dev-2026-12. The current two-pass sequence in
`text/gpu_test.odin:render` remains the reference. When text is visible it
stores the quad result and loads it again for sprites. Keeping both pipelines
in one render encoder removes that intermediate attachment boundary and lets
Apple GPUs keep the result in tile memory. Actual traffic and timing depend
on the device. No shader, window, layout or consumer changes are required.

## Public contract

In package `gekko_text`, called as `text.encode_composite`:

```odin
encode_composite :: proc(
    p: ^Painter,
    cmd: ^MTL.CommandBuffer,
    rpd: ^MTL.RenderPassDescriptor,
    logical_size: [2]f64,
    quads: []metal.Quad,
    draws: []Draw,
    clear: MTL.ClearColor,
) -> Error
```

Success means one Clear/Store render pass, one encoder, and one endEncoding.
The caller supplies color attachment zero. Clear once even with two empty
slices or no surviving geometry. Paint all visible quads in slice order,
then all visible sprites in slice order. A sprite-only composite still clears.
Return `.None` after closing the encoder. The caller may immediately append
a blit or another pass.

Keep `metal.encode_quads`, `metal.encode_quads_stats` and `text.encode` signatures,
defaults, error conventions and behavior. Standalone text still takes a
texture, loads initialized contents and opens no pass for zero visible draws.
Standalone quads still clear on empty input, return static error strings and
zero optional stats before validation. Keep the existing package dependency
from text to metal.

## Scope and ownership

Use one synchronous borrowed-encoder procedure across the package boundary
in `metal/renderer.odin`. Proposed signature in the metal package:

```odin
emit_quads :: proc(
    r: ^Renderer, enc: ^MTL.RenderCommandEncoder,
    logical_size: [2]f64, pixels: [2]int,
    quads: []Quad, stats: ^Encode_Stats,
)
```

The pass owner supplies a fresh, active, compatible encoder with full-target
viewport and default full scissor. The borrow lasts only for the call.
`emit_quads` binds the quad pipeline and consumes the existing stack batch.
It never opens, ends, releases, saves or returns the encoder. It leaves the
quad bindings dirty. Stats are additive within this helper. Composite passes
nil. Only the standalone stats wrapper resets the counters.

In `text/painter.odin`, extract a private read-only draw preflight returning
visibility and Error, and a private `emit_sprites` borrowing the same encoder
and immutable dimensions, scale and draw slice. Move each rendering loop
once. Both standalone wrappers and composite call the respective emitters.
Keep shared target checks in read-only helpers, preserving each wrapper's
error mapping and target requirements. No callback context, global encoder,
persistent scratch buffer or second implementation of batching.

The composite procedure owns the encoding scope. Establish a scoped
autorelease pool before Metal queries. After preflight configure attachment
zero, create the encoder and immediately defer its end on success, inside
the pool lifetime. Set the viewport once, emit quads, then emit sprites
only if visible. Neither emitter can return an error. A nil encoder is a
driver failure (`.Metal`) that cannot be prevalidated. Save and restore the
previous load action, store action and clear color on that path. Never end
a nil encoder. On success leave the configured values as in encode_quads.

The caller lends an encodable, uncommitted command buffer with no open
encoder, an exclusively mutable descriptor and live resources. Require a
standard full-size 2D level-zero color pass with no other active attachments,
resolve, depth or stencil. Keep inputs and sprite metadata stable through
return. Painter borrows Renderer and owns its pipeline. Sprites own their
textures. Keep GPU resources alive through completion, drain before teardown
and destroy Painter before Renderer. Submission, presentation and completion
errors belong to the caller. Encoding performs no upload of bitmap data,
CoreText work, Odin heap allocation, commit, wait or readback.

## Preflight before any setter or encoder creation

1. Reject a missing or unready painter or renderer, missing device, queue or
   required pipeline with `.Not_Ready`. Reject nil command buffer, descriptor
   or missing color-zero texture with `.Bad_Input`. Check command and target
   device identity against the renderer, BGRA8Unorm, sample count one,
   explicit RenderTarget usage and compatible attachment configuration
   (`.Metal`). Reject an alternate mip, slice, depth plane or render extent
   that would invalidate full-texture placement. Do not change the caller's
   texture binding.
2. Snapshot pixel width and height once. Use `scale_for_target` to reject
   zero extent, nonpositive or nonfinite logical axes and invalid derived
   scales. Reject nonfinite clear components with `.Bad_Input`. Pass valid
   clear values through unchanged.
3. Validate every draw, including empty sprites, fully clipped draws and
   draws after the first visible one. Follow `encode` in order. Check sprite
   readiness (`.Not_Ready`), recorded device (`.Metal`), both axes with
   `scale_matches` (`.Stale_Scale`), then actual texture device (`.Metal`).
   Accept the textureless empty form produced by upload. For composite
   reject inconsistent dimensions, unsafe bearings or scale, incompatible
   sprite textures and sampling the render target itself. Use upload's
   dimension and offset bounds before arithmetic. Call `plan_draw` and
   propagate its error, including nonfinite clip far edges, invalid baselines
   and scaled coordinates outside the strict magnitude limit of 1e9.
   Keep only a visibility flag. Recompute placement during emission using
   the identical snapshot. Stable inputs make this deterministic.
4. Individual invalid quads are defined skips in `metal/geometry.odin`.
   Preserve that rule for malformed bounds, clips and colors, zero alpha,
   empty intersections and subpixel misses. There is no fallible per-quad
   operation requiring a second walk. A skipped quad alone cannot cancel
   the clear. A rejected draw anywhere cancels the entire composite.

Every input error leaves the descriptor, command stream and target untouched.
In particular, never call the standalone quad pass before checking sprites.

## Rendering invariants reviewed against the existing loops

- `quad_pixel_box` intersects bounds, clip and viewport in points. Each edge
  maps by clamped `ceil((edge / length) * pixels - 0.5)`. Preserve half-open
  boxes, top-left coordinates and existing NDC conversion. Skips consume no
  slot. Flush each 127 live records (4064 bytes) and the final nonempty
  prefix through `flush_quad_batch` before switching pipelines. For V visible
  quads the stats remain ceil(V/127) draws, V instances and 32V bytes.
- Straight quad RGB contributes C·a. Premultiplied sprite RGB contributes C
  directly. Both add D·(1−a) and produce alpha a+b·(1−a). Keep both pipeline
  states and their distinct source RGB factors. Never sort by texture,
  merge overlapping draws or multiply sprite alpha twice.
- Derive independent X/Y scales from actual pixels per point. Snap each pen
  with floor(baseline·scale + 0.5), then add integer bearings. Preserve the
  full sprite rectangle and origin even for negative offsets. Intersect the
  pixel clip from `plan_draw` with sprite and target for the scissor only.
  Rebind the sprite pipeline, set each visible draw's own scissor, replace
  vertex slot zero and fragment slot zero with the 32-byte constants and
  bind texture zero. `sprite.metal` reads floor(position) minus original
  origin. Clipping never shifts or stretches ink.

## Acceptance checks for implementation

**Offscreen differential tests.** Extend the readback pattern in
`text/gpu_test.odin`. Share fixture creation and blit code. Render identical
inputs to independent private targets using the standalone pair and the
composite. Check command completion and compare every BGRA byte excluding
256-byte row padding. Require exact equality and report the first differing
coordinate, channels and maximum delta. Keep independent known-pixel checks
and the existing CPU model since both paths share emitters.

At 1× and 2× rasterize fresh CoreText fixtures. Include 127, 128 and 255
visible quads with skipped records interspersed and differently colored
translucent overlaps across indices 126/127. Overlay multiple overlapping
translucent sprites with distinct fractional clips, negative origins, half
pixel ties and a larger clip after a small one. Reverse each group's order
separately and require changed overlap pixels. Cover transparent and opaque
clears, either slice empty, both empty, all skipped, empty sprites and
fully clipped text. Check outside-clip pixels against the background.

**Failure atomicity.** Seed a nonuniform sentinel independently. Record
descriptor fields with actions and clear distinct from the requested ones.
Supply visible backgrounds and a valid draw followed by a failing one.
Check exact Error and unchanged descriptor, then append a blit to that same
command buffer, commit, require completion and compare every sentinel byte.
Repeat for stale scale, destroyed sprite, NaN, overflow and wrong device
where available. Exercise nil arguments, invalid extent, wrong format,
usage and sample count separately with compatible readback where possible.
Report unavailable device cases explicitly. Count allocator calls around
encoding only. Review the call graph for one encoder and one deferred end.

**Proof.** In `text/Composite.lean` use `metal.Batch`'s
`Gekko.Metal.Batch.batching_correct` to flatten optional quad records.
Tag quad and sprite events distinctly. Prove the emitted trace equals
stable visible quads appended to stable visible sprites. By fold-left over
append, prove equality to two successive folds from clear for any ordered
pixel update, including empty groups. For signed integer half-open boxes
prove scissor membership iff membership in target, clip and sprite on both
axes, disjoint intersections admit no pixel, and subtracting the unchanged
origin yields in-bounds texels. Floating-point rounding, shader execution
and attachment precision remain device-test obligations.

**Optional benchmark.** Put a separate main package in `text/bench`.
From the checkout root run `odin build text/bench -o:speed -out:.raven/composite-bench`
then `.raven/composite-bench`. Prebuild identical offscreen targets, pipelines,
quads and uploaded sprites. Warm both modes for 30 pairs, then measure 200
pairs alternating AB and BA. Use one command buffer per sample on the same
queue. Exclude setup and blits. Time CPU encoding separately from completion.
After successful completion use GPU end minus start timestamps, flag missing
or invalid timings and report sample counts, median, p95 and paired deltas
with device, dimensions, scale and visible counts. Keep waits in the harness.
Report measured results even if fusion is slower.

Coordinator checks include `odin test metal -out:.raven/metal-test`,
`odin test text -out:.raven/text-test` and, after `mise run build:raven`,
`.raven/raven lean prove text/Composite.lean` for compilation and axiom audit.
Run in the foreground with complete logs and exit statuses under `.raven`.
Missing GPU access or incomplete logs leave verification outstanding.
