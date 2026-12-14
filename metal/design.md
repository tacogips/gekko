# Gekko colored quads on macOS Metal

The renderer consumes one ordered slice per frame. A resizable AppKit demo and a windowless GPU test call the same Metal pass encoder. Only the window path presents. Target Odin dev-2026-12 with `vendor:darwin/Metal`, `vendor:darwin/MetalKit` and `vendor:darwin/AppKit`, plus Odin core and system frameworks. Keep the renderer and embedded MSL in `metal/`, the executable in `metal/demo/` and generated files in `.raven/`. Building or testing must never launch the demo.

## Rust behavior carried forward

The checkout has no designated Rust renderer. The reference here is the locally installed Rust crate `gpui-0.2.2`, under its `src/` directory. It supplies behavioral examples only. Gekko has no Rust dependency.

| Reference | Observable contract and Odin decision |
| --- | --- |
| `scene.rs`, `insert_primitive`, `finish`, `Quad` | Cull empty content-mask intersections and preserve resolved paint order. The caller supplies final order, including ties, and one effective mask per quad. |
| `platform/mac/shaders.metal`, `quad_vertex`, `quad_fragment` | Transform scaled geometry into the viewport and limit coverage to the mask. For axis-aligned solid fills, intersect edges before drawing. No border, gradient, radius or texture state is needed. |
| `platform/mac/metal_renderer.rs`, `draw_quads`, pipeline creation | Use BGRA8Unorm and source-alpha RGB blending. Rust adds alpha with factors One and One. Gekko chooses source-over alpha, identical on the opaque demo background but different on translucent destinations. |
| Same file, drawable acquisition, submission and completion handler | A missing drawable skips a frame. Submitted data must outlive CPU encoding. Rust recycles instance storage on completion. Small copied constants avoid a reusable instance buffer here. |

## Scene boundary

Proposed public Odin values follow. All coordinates are logical points relative to the view's top left, with positive Y down.

```odin
Rect :: struct { x, y, width, height: f64 }
Quad :: struct {
    bounds, clip: Rect,
    rgba: [4]f32,
}
```

A client walks its paint list back to front, intersects ancestor clips starting with the logical viewport, and appends each solid fill with its current clip and straight, normalized RGBA. Restore the parent clip on pop. Use the viewport for an unclipped fill. A zero clip is empty. Convert any scene color representation once at this boundary. Do not apply backing scale in the client. The renderer borrows `[]Quad` read-only until encoding returns. It neither retains pointers nor imports the scene package. IDs, input and inclusive hit-test bounds stay with the client.

## Coverage and ordering invariants

Let the logical extent be `Lw × Lh` and the attachment's actual pixel extent be `W × H`. Require finite positive logical dimensions and nonzero pixel dimensions. Skip an unavailable or collapsed view before division. Reject invalid explicit test targets. Snapshot both extents for each pass.

1. Skip a quad if any component or computed far edge is nonfinite, either rectangle has nonpositive extent, or any color channel falls outside [0,1]. Alpha zero is a no-op. Negative origins are valid.
2. Intersect bounds, clip and viewport in f64 using maximum lower and minimum upper edges. Discard if either lower edge reaches or exceeds its upper edge. Treat each interval as half-open.
3. For each clamped logical edge `e` on an axis of length `L` with `N` pixels, use `clamp(ceil((e / L) * N - 0.5), 0, N)` before integer conversion. A pixel belongs exactly when its center lies inside the scaled interval. Apply the same rule to both ends. Shared edges neither leave gaps nor double-blend. Skip a collapsed pixel span. Every emitted box satisfies `0 <= left < right <= W` and `0 <= top < bottom <= H`.
4. Draw surviving indices in strictly increasing slice order. Each covered sample receives one contribution per quad. For straight source `(C,a)` and premultiplied destination `(D,b)`, the next stored value is `(C*a + D*(1-a), a + b*(1-a))` subject to UNorm rounding. Outside coverage the previous value is unchanged. An empty list still clears and stores the target.

## One Metal pass

Initialize once with `MTL.CreateSystemDefaultDevice`, a new command queue, and a library compiled via `newLibraryWithSource` from MSL embedded with Odin `#load`. Resolve vertex and fragment functions and create one render pipeline on that device. Use sample count one, BGRA8Unorm attachment zero, additive operations, source factors SourceAlpha for RGB and One for alpha, and OneMinusSourceAlpha for both destination factors. Disable depth testing and culling. Report the failed stage and NSError text on compilation or pipeline failure.

The common encoder borrows a command buffer, render pass descriptor, logical extent and quad slice. Validate the attachment device, format and sample count. Set load Clear, store Store and opaque black clear by default. Bind the full pixel viewport and pipeline once. For each visible box convert pixel edges to NDC with `x = 2*p/W - 1`, `y = 1 - 2*p/H` using floating point. Upload two contiguous four-float arrays containing left/top/right/bottom in NDC and straight RGBA via `setVertexBytes` at slot zero. Assert offsets 0 and 16 and size 32 against the MSL pair of float4 fields. The vertex function indexes a four-corner triangle strip by vertex_id in TL, TR, BL, BR order and emits position with z=0, w=1. The fragment function returns the interpolated constant color. End encoding exactly once. The caller owns submission and may append a blit.

## Window, lifetime and errors

- On the main thread create NSApplication, a titled closable resizable NSWindow and an autoresizing MTKView as its content view. Configure the same device, format and sample count, automatic drawable resizing and continuous drawing. Show overlapping translucent and clipped fills sized from current bounds. Only explicit demo execution enters the event loop.
- Install `MTK.View_setOdinDelegate`. Keep the OdinViewDelegate and its user_data at stable addresses until detached. The binding retains the Objective-C wrapper but borrows the Odin record. Restore Odin context in C callbacks and scope temporary Objective-C objects to an autorelease pool per frame.
- On drawableSizeWillChange invalidate layout. On draw, read current bounds and the current render pass and drawable from the same view cycle. Require attachment zero to be that drawable's texture. Derive each scale from the actual texture and bounds, including after display moves. Never cache a drawable or assume 2×. Skip nil drawable/pass or transient size mismatch and retry on a later callback.
- Use a standard retained-reference command buffer per frame. Encode, schedule presentDrawable once, then commit once. Never present an offscreen texture. No CPU wait in the draw loop. Copied constants can leave scope immediately. Keep a retained reference to the last submission for shutdown and inspect asynchronous command errors via completion reporting without capturing borrowed frame memory.
- State progresses from empty to ready to draining to empty. Only ready accepts draws. On close stop callbacks, detach the delegate, stop the app loop and drain outstanding queue work before freeing state. Use explicit window ownership with releasedWhenClosed disabled. Balance owned Create/new/alloc/retain references once, including partial initialization in reverse order. Release temporary library and function references after pipeline creation. Borrow view getters and autoreleased objects only within their valid scope.
- Missing device, allocation or encoder failure, invalid pipeline, and GPU errors are failures. End any active encoder and abandon uncommitted failed work. Report diagnostics and exit unsuccessfully. Escalate blocked or failed checks to the coordinator with exit status and complete log path.

## Verification plan

Run foreground builds and tests from the checkout root. Direct executables, temporary outputs and complete stdout/stderr logs to `.raven/`. Capture each final process status, including failures. A truncated log or pending process cannot establish success.

1. Check geometry with empty and disjoint clips, touching edges, negative origins, nonfinite values, overflowing far edges, fractional center ties and independent X/Y scales. Compare small grids against direct pixel-center membership. Verify stable ordering through skipped inputs.
2. Build the demo without running it. Keep manual checks for close, live resize, minimize/restore and moves between display scales separate from automated evidence.
3. On a real device allocate a private BGRA8Unorm render-target texture. Use the common renderer and pass encoder, then blit level zero into a shared MTLBuffer on the same command buffer. Check arithmetic for `stride = align_up(4*W, 256)` and `stride*H`. End the blit, commit, wait for completion and require Completed before reading bytes at `y*stride + 4*x` in BGRA order. Keep buffer and texture alive through comparison. No window or drawable is needed.
4. With an 8×6 point viewport and 16×12 pixels, draw opaque red over the viewport clipped to (1,1,4,3), then half-alpha blue at (3,2,4,3) with full clip. Expect RGBA black at (1,2), red at (2,2), approximately (128,0,128,255) at (6,4), blue over black at (10,4) and black at (6,10). Reverse order and require red at (6,4). Allow one byte of rounding per blended channel. Repeat at 1×, with a new odd-sized target and with an empty list to expose stale dimensions or contents. Include a transparent clear case to distinguish alpha factors. Missing GPU access is a failed verification.
