# Interleaved sprites on a host Metal encoder

Design and acceptance plan for macOS AppKit and Metal, Odin dev-2026-12.
This document proposes a contract. It contains no measured results.

## Host sequence

Bukko can keep a canvas pass open across text spans. Emaki can submit a
contiguous slice of text.Draw in place of its per-sprite loop. The host
owns the ordered stream. Each span refers to a checked range in stable
caller storage. For example, path A, sprites B, quad C, sprites D must
execute as A B C D even when B and D use the same texture. Never sort by
kind, clip or texture. Flush the last partial batch before returning to
the host. Keep text.encode, text.encode_composite and existing metal and
paths APIs and behavior intact.

Provide two synchronous operations in gekko_text, following the
paths/encode.odin split. Names below describe roles.

1. Validate a sprite slice against a ready painter, actual target texture
   and logical size without an encoder. Return text.Error. Accept empty
   slices after target validation. Use the same checks during emission.
2. Emit one slice given those inputs and a borrowed active render encoder.
   Check encoder presence and device and finish slice preflight before
   **any** setter. Return the first error with zero encoder state changes.
   A valid slice with no visible sprites also issues zero commands.

The second check makes isolated calls safe. It cannot undo earlier spans.
Before opening a pass, the host must validate the **entire frame** including
span tags and ranges (check count against length minus start), descriptor,
command buffer, clear values, all sprite slices and paths.validate_draws
for every path slice. Preserve metal's skip semantics for malformed quads.
On rejection do not clear, change the descriptor, create an encoder or
submit partial rendering. Freeze all inputs between validation and emission.
Include both scans in CPU measurements.

After success the host opens a single pass, sets the full viewport and
scissor, then dispatches in order to paths.emit_paths, metal.emit_quads
and the sprite operation. Clear once for a new image or load initialized
contents for an overlay. Store once. An empty frame that requests clear
still needs that pass. An empty overlay needs none. Handle nil encoder
creation as a Metal failure. End a successfully opened encoder exactly
once, including on unexpected failure, and discard failed command buffers.

## Reviewed boundaries

- Follow text/composite.odin readiness and target checks. Require ready
  painter and renderer with live pipelines, queue and device. Match command
  buffer, encoder, target and sprite devices to that device. Require a
  single-sample 2D BGRA8Unorm RenderTarget. Use the actual texture width
  and height. Reject missing inputs, unsupported textures and invalid sizes
  even when the draw list is empty.
- The host checks the descriptor before opening it. Color zero must bind
  that exact texture at level, slice and depth plane zero. Require no
  resolves, extra colors, depth, stencil, rate map or layered rendering.
  Width and height overrides must be zero or match the texture. Require
  finite clear components for clear and storage compatible with load/store.
  The encoder alone cannot certify attachment identity, dimensions or
  active lifetime. These remain explicit host obligations.
- Use scale_for_target and preflight_draws with the real **non-nil**
  strict_target. Standalone encode passes nil and does fewer checks.
  Validate every entry including invisible entries and the overflow tail.
  Preserve .Not_Ready, .Bad_Input, .Metal and .Stale_Scale distinctions.
  Check metadata bounds before arithmetic, scale_matches, empty sprite
  shape, texture device, dimensions, format, type, samples and ShaderRead.
  Repeated texture pointers still require consistent per-sprite metadata.
  Reject direct target sampling. Require independent uploaded sprite
  storage since pointer inequality alone cannot exclude aliasing views.
- Keep logical dimensions, baseline, clip endpoints and independent axis
  scales in f64. Use plan_draw_with_clip unchanged. Require finite inputs
  and sums and absolute scaled baseline below 1e9. Snap each axis once
  with floor(baseline * scale + 0.5), then add integer bearings. Clamp
  logical edges before metal.edge_to_pixel. Cull empty half-open
  intersections. Scissor to clip intersected with target, retaining the
  full sprite origin and geometry. Only narrow at the existing constants
  boundary. Keep sprite.metal integer texel reads and premultiplied
  One / OneMinusSourceAlpha blending.
- The host lends an exclusive active compatible encoder with default
  raster state and an uncommitted command buffer. Keep resources immutable
  through encoding and GPU resources alive through completion via retained
  references or explicit host retention. The helper never creates, ends,
  retains or releases an encoder, changes attachments, commits, presents,
  waits, uploads textures or reads back. Keep the renderer alive through
  painter use. Never cache borrowed pointers for another call.

## State and bounded work

For visible work set viewport (0, 0, width, height, 0, 1) and full pixel
scissor **before** calling emit_sprites. In text/painter.odin its local
bound_scissor starts full, so a full first clip can otherwise inherit a
narrow host scissor. Its nil bound_tex forces the first texture bind.
Rebind the sprite pipeline and vertex bytes on every visible borrow.
Allow texture and scissor elision only within that uninterrupted borrow.
Restore full scissor on exit and leave the viewport full. Pipeline,
vertex slot zero and fragment texture zero are dirty. Each subsequent
producer must bind its own required resources. In particular,
metal.emit_quads assumes full scissor and paths.emit_paths expects full
viewport. A host changing either must reestablish both before these calls,
including after an invisible sprite borrow that changed nothing.

Use one stack pair of [SPRITE_BATCH_CAP]Sprite_Constants and Draw_Bind
arrays per emitting call. Validation alone can pass zero-length scratch.
Keep the first 127 visible records saved by preflight. Only when visible
count exceeds saved count pass draws[tail_start:] to emit_sprites.
tail_start is the input index after the last saved visible draw, which
can exceed 127. Replan that suffix into the same arrays. Each upload
covers 1 through 127 records of 32 bytes (at most 4064 bytes). Restart
vertexStart at zero for each upload and advance by four per strip.
One visible sprite still costs one draw. No frame-sized plan, dynamic
growth, recursion or Odin heap or temporary allocations during validation
or encoding. Metal's internal command storage is outside this count.

## Acceptance gates

1. In text/Interleave.lean model arbitrary ordered tagged spans, skipped
   entries, saved prefix and chunked suffix. Prove flattening preserves
   the visible trace and hence any ordered pixel fold, including empty
   spans. Prove bounded chunks and rejection before any output on a late
   invalid entry. Model the full-scissor handoff or test it on device.
   Follow text/Composite.lean and metal/Batch.lean. The pinned
   vendor/raven/cli/lean.odin prove command compiles with warnings as
   errors and audits axioms. The model cannot establish Metal or floating
   point behavior.
2. Exercise nil and unready objects, wrong devices where available,
   invalid targets and descriptors, nonfinite or overflowing geometry,
   stale scales, corrupt empty and repeated sprites, and target feedback.
   Place failures after visible work, after capacity, under empty clips
   and in the last span. Assert exact errors and zero pass starts for
   frame rejection. On a live encoder bracket a rejected or invisible
   borrow with a state-sensitive sentinel draw and check unchanged pixels
   against a control without the borrow. Never deliberately send invalid
   descriptors or ended encoders to Metal. Count allocator calls with
   both context allocators instrumented around warmed validation and
   emission, including overflow and errors. Require zero.
3. Run actual Metal at 1x and 2x with independent identical targets.
   Reference the existing split sequence using one initial clear,
   Store at each host break, text.encode for each sprite span and Load
   on resumed host passes. Use the same path and quad emitters in both
   routes. Avoid an extra resume after a terminal sprite. Compare with
   one host pass. Append a readback blit after ending each route, wait
   for successful completion, and compare every active BGRA byte ignoring
   row padding. Require equality and report first mismatch, coordinates,
   channels, maximum delta and count. Check known clear, covered and
   untouched pixels so two blank images cannot pass. Require clean Metal
   API validation and successful completion. Missing Metal is unchecked.
4. Cover repeated path/sprite/quad/sprite cycles and reversed overlap
   with translucent colors, alternating and repeated textures, narrow
   then full clips, negative origins, fractional edges and both sides
   of half-pixel ties. Include a nonuniform fractional scale fixture.
   Poison incoming viewport, scissor and texture with legal different
   state, then draw a full-clip sprite. Follow a narrow last sprite with
   a quad and separately a path outside that clip. Include sprite-only,
   empty, fully clipped and empty-sprite spans, and 126, 127, 128, 254
   and 255 visible sprites with invisible holes around batch boundaries.
   Verify ordered pixels and expected upload and draw counts.

## Performance decision

Use the same fixtures, clear, target size, prepared paths, quad data,
texture identities, clip pattern, span boundaries and one command buffer
per frame for both routes. Include many alternating singleton spans,
alternating multi-sprite spans, overflow, sprite-only and empty controls
at both scales. Count actual successful render encoder creations including
text.encode passes, using instrumentation or a separate Metal capture.
Do not infer passes from span count. For N visible sprite spans each
between nonempty host runs the expected split count is 2N+1 versus one.
Report observed counts alongside visible draws and uploads.

Use release builds with validation disabled for timing. Prebuild resources
and verify pixels outside timing. Alternate AB/BA with equal warmups
(proposed 30 pairs) and at least 100 measured pairs per case. Measure
monotonic CPU time from frame validation through final endEncoding,
excluding submission, waits and readback. Separately measure completed
command buffer GPUEndTime minus GPUStartTime without readback work.
Record hardware, OS, toolchain, workload, sample counts, failures,
median and p95 per route and paired deltas (shared minus split) in ms.
Flag absent, nonfinite or unordered timestamps. Never substitute wall
time. Require complete successful pairs for a timing conclusion.

Require one shared pass for clear workloads, unchanged output and zero
encode allocations. Claim a CPU or GPU improvement only for the measured
metric and workload when repeated runs show a negative median paired
delta beyond run-to-run variation. Report regressions and inconclusive
results including control cases. Pass reduction alone establishes no
timing gain.

## Foreground verification recipe

Run from the checkout root with pinned tools installed locally. The
model, device tests and benchmark are implementation deliverables.
The proposed benchmark default runs the matrix above. Record its actual
arguments and defaults with results. Each command below writes a separate
log under .raven and prints its exit code and path. Preserve logs per run.

```sh
mkdir -p .raven
run_interleave_check() {
    log_path="$PWD/.raven/interleave-$1-$$.log"
    shift
    "$@" >"$log_path" 2>&1
    result=$?
    printf 'exit=%s log=%s\n' "$result" "$log_path"
    return "$result"
}
run_interleave_check raven mise run build:raven || exit $?
run_interleave_check proof .raven/raven lean prove text/Interleave.lean || exit $?
run_interleave_check tests env MTL_DEBUG_LAYER=1 odin test text -out:.raven/text-test || exit $?
run_interleave_check build odin build text/bench_interleave -vet -o:speed -out:.raven/interleave-bench || exit $?
run_interleave_check timing env MTL_DEBUG_LAYER=0 .raven/interleave-bench || exit $?
```

Only a complete log with terminal exit zero and the required checks
actually executed counts as passing. Keep captures and binaries under
.raven. Consumer migration and mise tasks belong to the coordinator.
