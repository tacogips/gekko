# From a committed window to Metal fills

The window is the source of truth for both drawing and picking. On the main thread, project one committed scene into caller-owned quads, encode them in order, and let the window continue to route input by ID. The projection has no native callbacks, allocation or input side effects.

This design targets macOS and Odin dev-2026-12. The planned `bridge` package imports `ui "../ui"` and `metal "../metal"` (package `gekko_metal`). Only `bridge/demo` needs AppKit and MetalKit window integration. Keep the existing UI, Metal and shader interfaces unchanged. Rust sources are behavioral references only.

## Contracts carried over from Rust

| Local reference | Behavior to preserve |
| --- | --- |
| gpui-pre 0.3.14, `src/window.rs`, `with_content_mask` and `Frame::hit_test` | Intersect on push, restore on pop, test later hitboxes first under their recorded masks. GPUI can collect several hits. Gekko resolves a single winner through `ui.window_pick`. |
| gpui-pre 0.3.14, `src/geometry.rs`, `Bounds::contains` | Ordinary geometry includes its low edges and excludes its high edges. |
| `../bukko-legacy/src/ui/doc_popups.rs`, `OverlayRect::contains_point` and `resolve_popup_hit_owner` | Check finite inputs and nonnegative sizes. Compare inclusively against f32 sums. Foreground can block and the last matching popup wins. Active-popup and close-control exclusions affect raising after selection. Leave raising to the client. |
| `../emaki-legacy/crates/emaki-pdf-gpui/src/catalog_view.rs`, `down_row`, `up` and `on_mouse_up_out` | Focus on press, retain the gesture origin and handle release outside. Keep the original transform in client state across repaints. |
| gpui 0.2.2, `src/scene.rs`, `insert_primitive` and `finish` | Discard empty masked fills and honor resolved layer order. Gekko's command sequence already resolves ties. Sorting again could change translucent overlap. |

## Projection and ownership

Proposed public entry point in `bridge/bridge.odin`

```odin
Project_Error :: enum { None, Closed, Short_Output }
project :: proc(w: ^ui.Window, dst: []metal.Quad) -> (count: int, err: Project_Error)
```

1. Reject a nil or uninitialized window with `(0, .Closed)`. An initialized empty scene succeeds with zero fills. Borrow `ui.window_commands(w)` once. A build in progress leaves this view on the previous committed buffer.
2. Count surviving fills with a private, deterministic `command_quad(c: ui.Command) -> (metal.Quad, bool)`. If `len(dst)` is too small, return the required count and `.Short_Output` without writing anything. A caller can avoid retry by providing one slot per committed command.
3. Walk the same slice forward, using the same helper. Copy each survivor to the next slot. Return the written count and `.None`. Leave the tail untouched. Only on success pass `dst[:count]` to `metal.encode_quads`, including the empty slice for a clear-only pass. Two linear scans use constant auxiliary space.

Require exclusive, nonaliasing destination storage. No mutation, event delivery, commit or close may interleave the scans. The command borrow expires on successful commit or close. Quads contain only copied numbers and remain usable after buffer reuse or window destruction until the caller overwrites or frees them. The renderer copies constants with `setVertexBytes`, so the CPU slice can be reused when encoding returns. GPU resource lifetime continues through submission.

Keep `ui.Window` at a stable address, pass by pointer, and keep its allocator alive through `ui.window_close`. The demo can use fixed quad storage sized to its maximum command count, including focus decoration. General callers can allocate a larger replacement before discarding old storage. On failure skip submission and retry from the current committed scene. Never present a stale prefix as a new frame.

## Endpoint conversion

All geometry uses logical points from the view's top left. The renderer intersects with a zero-origin view. Preserve absolute scene coordinates even when the UI viewport starts elsewhere.

- Treat decoration, blocker and target alike. Skip empty snapshots, invalid rectangles, colors failing `metal.color_valid` and zero alpha. Copy straight RGBA unchanged for source-over blending. Color rejection affects painting alone.
- Obtain command endpoints from `ui.rect_bounds`. Compute each axis as `lo = max(0, command.min, clip.min)` and `hi = min(command.max, clip.max)` in f32. Use the command's saved effective clip, which already includes the finite viewport and every ancestor. A positive infinity from a finite origin plus extent is bounded here. Reject nonfinite final edges or `hi <= lo` on either axis.
- Widen the **endpoints** individually. Construct each extent as `f64(hi) - f64(lo)`. Store the resulting preclipped rectangle in both `bounds` and `clip`. Their intersection is idempotent. Clipping away negative coordinates first avoids cancellation when Metal reconstructs a small positive far edge from a very large negative origin. The original mask remains in the UI command.
- Avoid widening the original width before addition, which changes f32 rounding. Avoid the f32 extent returned by `ui.raster_bounds` for this conversion, since subtracting and adding back can move a far edge. For example, f32 endpoints 1 and 33554432 give a rounded f32 span of 33554432. Adding that span to 1 in f64 overshoots by one.
- Leave upper view clipping, pixel-center rounding and Y inversion to `metal.quad_pixel_box` and the renderer. A logical survivor may cover no pixel. Never apply backing scale here. Touching edges and collapsed overlays can still win closed hits. Disjoint clips stay empty. Never infer input eligibility from the output slice.

## Native demo and transaction boundaries

Follow `metal/demo/main.odin` for the stable app owner, callback context, autorelease pools, renderer device, single-sample BGRA8Unorm view and retained submission. Replace the hard-coded quad list with a `ui.Window`, two persistent focusable target IDs, a clipped draggable foreground card over a second target, a blocker strip and a pass-through focus outline. Allocate IDs once with `window_allocate_id`. Never recycle retired IDs or derive them from command positions.

**Publication.** Build from a candidate model and current positive, representable view bounds. Begin a zero-origin viewport, add commands in paint order, balance all pushes and check every result. Abort an opened builder on operation failure. A failed build rejected by `ui.commit_frame` already discards staging. Keep the previous published model, commands, capture and focus on rejected publication. Input transitions that already occurred remain in force. Publish candidate geometry only upon successful commit. Deliver returned effects through `ui.deliver` while old routes are alive. Removal can emit Cancel followed by Blur, even though the old ID is absent. A clipped but registered ID survives. Schedule rebuilds outside effect delivery so a deferred commit is never mistaken for publication.

**Events.** Use an MTKView subclass with AppKit responder methods for primary down, dragged and up. Convert `locationInWindow` to view coordinates once, subtract the bounds origin and use `height - localY` for an unflipped view. Narrow to f32 after conversion. Preserve out-of-bounds points. Call `ui.input_down` (which picks in reverse), `input_move` and `input_up`, then deliver effects synchronously. Ignore other buttons. A blocker clears focus and prevents capture. A decoration never intercepts. Draw focus from `window_focus`.

On Down save the owner, press point and original card origin. For captured Move and final Up compute original origin plus pointer displacement, even over another target. Ignore hover for drag updates. Finish once on Up. On Cancel discard the drag anchor and keep the last published position. Handle tracking interruption with `input_cancel`. On `windowDidResignKey` deliver `ui.deactivate` immediately, clearing capture before focus. On `windowDidBecomeKey` call `ui.activate`. Ignore stale releases. Request display after state changes, cancellation and resize.

**Drawing and shutdown.** Use paused, display-on-demand MetalKit drawing. Rebuild dirty geometry before projection. Read logical bounds, pass and drawable in one callback. Skip collapsed views and retry transient nil or mismatched attachments on a later display cycle. Encode against the actual attachment using the current logical dimensions. Present and commit only after success. GPU failure cannot undo a published UI transaction. Report the error and stop safely. On close disable callbacks, detach delegates, close the UI with its sink still live, then release routes. Wait for and release the retained last submission, drain the renderer and release owned native objects. Never retain event, pass or drawable pointers across callbacks.

## Proof obligation for bridge/Bridge.lean

Model a command list with unique source indices, including repeated identical colors and geometry. Let `f : Command → Option Quad` denote the pure helper and `emit` map a tagged command to its original index paired with the surviving quad, or none.

Prove by induction on the input that the forward writer with initial prefix `acc` produces `acc ++ xs.filterMap emit`. In the none case the prefix is unchanged. In the some case append exactly one tagged result and use append associativity. Prove that mapping first projections over the emitted suffix gives a sublist of the source indices. Thus strictly increasing input indices remain strictly increasing, and the count never exceeds input length. The prefix equality also rules out dropping a survivor, which the sublist property alone would permit. This proof covers list behavior. Numerical conversion, memory safety and native delivery require separate tests.

## Windowless acceptance checks

| Fixture | Expected observation |
| --- | --- |
| Paint A, push two overlapping clips, paint B, push a disjoint clip and paint C, pop back through both ancestors painting D and E | Assert exact survivor colors, rectangles and restored parent/root masks through their intersections. Reverse two translucent fills and check reversed output. Include painted blockers and decorations. |
| Closed edge shared by touching clips, zero-width overlay, transparent blocker, invalid color | No corresponding fills. Check closed hits, ordinary misses and occlusion directly on the original window. |
| f32 origin 16777216 plus width 1, span from 1 to 33554432, overflow with finite viewport, large negative clip minimum | First collapses. Second reconstructs 33554432 exactly. Overflow clips to a finite high edge. Compare against explicit expected endpoints and pixel boxes at two scales. |
| Sentinel destination with one slot missing, empty scene, two independent windows, repeated commits then close | Short output leaves every sentinel intact. Empty succeeds. Reuse both scene buffers and verify prior copied quads still match. Check closed-window failure and allocator balance. |
| Stage a different scene, abort, reject duplicate IDs and unbalanced clips while captured | Project before and after each rejection. Commands, pick, capture and focus agree with the prior commit. Rejection emits no effects. |
| Press, drag outside, reorder, release, remove, deactivate and reactivate in separate sequences | Assert ordered effect IDs, original drag offset, focus transfer, retained capture through clipping, Cancel before Blur on removal or resignation, no duplicate terminal event, and no inactive input. Nonfinite Up cancels. |

Run the following from the checkout root after implementation. Build the demo without launching it. Tests use CPU geometry and simulated input without an AppKit window.

```sh
mise run build:raven
mise exec -- odin test bridge -out:.raven/bridge-test
mise exec -- odin build bridge/demo -out:.raven/bridge-demo
.raven/raven lean prove bridge/Bridge.lean
```

The pinned `vendor/raven/cli/lean.odin` proof command checks warnings as errors and audits axioms. Use Lean core only. Run each check in the foreground, capture complete output under `.raven` and report its absolute log path and terminal exit status. These are planned implementation checks.
