# Gekko scene and input for macOS

One window owns one committed scene and one input state. A client records rectangles in back-to-front paint order, then publishes a whole frame. Drawing and picking read the same committed geometry. A drag belongs to a logical element even if the next frame moves it. This slice covers a primary mouse pointer and one keyboard focus target per window. Layout, text, widget gestures, scrolling, event bubbling and window creation stay with clients.

## Behavioral evidence and port choices

Read-only references relative to the Gekko checkout, plus the installed gpui-pre 0.3.14 crate used by both legacy clients. Implement independently in Odin dev-2026-12 using builtins and core. Any native integration uses macOS system frameworks only.

| Rust reference | Observable behavior and scope |
| --- | --- |
| gpui-pre, src/window.rs, with_content_mask, insert_hitbox and Frame::hit_test | Nested masks intersect and restore on scope exit. Picking visits later hitboxes first under their recorded masks. GPUI can collect multiple hits until blocked. Gekko returns one winner and supports pass-through decoration and blockers. |
| gpui-pre, src/geometry.rs, Bounds::contains | Ordinary bounds include the minimum and exclude the maximum on each axis. |
| Bukko src/ui/doc_popups.rs, OverlayRect::contains_point and resolve_popup_hit_owner | Finite f32 inputs, nonnegative sizes, all four edges inclusive. Foreground can block a popup. The last matching popup wins. Active popup and matching close control suppress raising it without retrying lower popups. Keep this raise decision in Bukko, separate from raw picking. |
| Emaki crates/emaki-pdf-gpui/src/catalog_view.rs, down_row, up and render | A persistent focus handle receives focus on press. The gesture retains its origin and finishes on release inside or outside. The client owns the original coordinate transform and page selection. |

The exact capture, cancellation and focus policies below are Gekko API decisions. They provide the behavior needed by these clients without reproducing GPUI's dispatch tree.

## Geometry and paint

Use logical view points, top-left origin, positive y down. Convert AppKit window coordinates into view coordinates once, accounting for flipped views. Apply backing scale only at rasterization. A renderer borrows commands during drawing, saves graphics state per command, clips, fills with the supplied RGBA color using source-over, then restores state. Never reorder by color, ID or opacity. Do not expand a raster fill by one pixel for inclusive input.

- Rect stores left, top, width, height as f32. Reject negative extents or any nonfinite component before arithmetic. A nonfinite point always misses. Provide an explicit overlay containment helper. Compare against f32 sums for right and bottom, preserving Bukko rounding. If finite operands overflow a maximum to positive infinity, every finite coordinate above the minimum passes that upper test, as in Bukko. Represent that limit internally by the largest finite f32 for closed comparisons. Clip against a finite viewport before submitting geometry to the renderer. Require representable viewport endpoints and spans.
- Use endpoint pairs for intersections. Begin with the viewport. Push takes componentwise maximum of minima and minimum of maxima against the parent. Record a distinct empty value for inverted intervals. Empty stays empty until popped. Never clamp disjoint intervals to a zero-size hit. Pop restores the previous value exactly. Snapshot the effective clip in each command.
- A command chooses ordinary half-open or overlay closed tests for **both** its rect and all clip boundaries, including the viewport. Preserve equality in the clip stack until this choice is known. Closed zero-width lines, points and touching edges can win a hit even though zero-area fills draw nothing. For ordinary bounds compare directly to the computed maximum, including an overflowed maximum. Keep invalid rectangles out of the command list and reject invalid clip pushes with a frame error.
- Each command is decoration, blocker or target. Pick in reverse submission order, skipping decoration and misses. Stop at the first containing blocker (no ID) or target (its ID). Opacity has no input semantics. Record close controls above their popup with separate IDs. Draw extra shapes for one target as decoration. Inspect the winner before applying Bukko's raise exclusions.

## Ownership and frame transaction

Use a distinct u64 ID, reserving 0 for none. The client assigns stable, window-local IDs from logical identity, independent of array indices, pointers and frame order. Never reuse a retired ID for another entity in that window. Treat exhaustion as an allocation failure. One target command per nonzero ID per frame. A target carries a focusable flag. Decorations and blockers use 0. A fully clipped target remains registered so dragging or scrolling out of view does not destroy its identity.

The window owns two scene buffers, each with allocator-backed dynamic command storage and a clip stack. Start with an empty committed scene, no capture and no focus. Use linear lookup initially, except that the open build keeps the set of its target IDs, owned by the window, so registration does not scan staging. Pass owners by pointer, never shallow-copy an owning array into another owner. Store values only in commands. No client objects, event pointers, Objective-C handles or borrowed frame memory survive dispatch.

1. Initialize with a caller allocator that outlives both buffers. Begin resets staging lengths, validates the viewport and installs the root clip. Allow one builder at a time.
2. Push, pop and append check errors. Underflow, invalid geometry, duplicate or missing target ID, allocation failure or unbalanced finish invalidate the build. Abort discards staging, retaining capacity. Failed publication leaves committed commands and input unchanged. Never silently drop a clip on failure.
3. Commit swaps complete buffers on the main thread, reconciles IDs once and returns effects by value. No input can observe a partial build. Borrowed command views expire at the next commit or destruction. A renderer needing longer access must make its own copy.
4. Deliver effects synchronously after mutation. Preserve the old client routing table through removal notifications. Defer reentrant changes, activation included, until delivery finishes and run them in request order. A deferred commit seals its build: later builder calls and commits are refused, and aborting it removes the queued publication, so a replacement build is never published by it. On window close deactivate, deliver effects, then release client routes and delete both buffers' arrays with their owning allocator. Reset the owner to zero. No per-event heap allocation is required.

## Input transitions

Return an ordered, fixed-capacity list of at most three effects carrying kind and ID, with point data for positional delivery. Omit effects to 0. A focus change emits Blur(old) then Focus(new), skipping unchanged focus. Capture C and focus F are independent. Use the current committed pick H. Ignore other mouse buttons at the adapter.

| Input | Delivery and next state |
| --- | --- |
| Down with C = 0 | Set F to H if focusable, otherwise 0. Emit focus changes, then Down(H). Set C to H. A miss or blocker clears focus. |
| Down while captured | Ignore duplicate press. |
| Move | Deliver Move(C) if captured, else Move(H). No state change. |
| Up | Deliver Up to the pre-event C and release it. Ignore an orphan Up. Leave F unchanged. Activation is a separate client decision. |
| Cancel | Emit Cancel(C) once and clear C. Keep F. A later Up cannot activate the cancelled target. |
| Request focus(id) | Accept a registered focusable ID or 0 to blur. Ignore invalid requests. Leave C unchanged. Keyboard input routes only to F. |
| Deactivate or close | Cancel first, then blur. Clear both. The adapter suppresses input until reactivated. |
| Commit | Cancel if C disappeared. Blur if F disappeared or lost focusability. Preserve other IDs through reorder, movement and clipping. No automatic transfer to the new hit. |

Ignore nonfinite Down and Move entirely. Treat nonfinite Up as Cancel so capture cannot stick. Pointer exit alone does not cancel. Forward primary dragged and released events outside the view, and cancel on native tracking interruption. Window resignation deactivates even if no release arrives.

## Quint specification and Odin replay

Plan ui/scene.qnt and ui/replay/main.odin. Keep Raven out of the shipping package. Use a finite independent specification with init, step and safe. Initialize to empty with C = F = 0 and no effects. Each next row records the **applied** op, integer argument, scene variant, C, F, probe hit, effect count and three ordered (kind, ID) slots padded with none. Canonicalize unused arguments to 0. Include previous C, F and variant as history for transition checks. Refresh history from pre-state on every step. Reset effects even on ignored inputs.

Use a closed viewport [0,6]², ordinary focusable A = 1 on [0,4)² and overlay focusable B = 2 on [1,5]² clipped first to [2,5]² then [1,4]². Thus B hits [2,4]². Include variants empty, AB, BA, A only, AB with B nonfocusable, AB with B disjointly clipped, and AB with a blocker over (3,3). Pop B's clips before adding A in BA. Use points (0,0), (1,1), (2,2), (3,3), (4,4), (5,5), (7,7). Define expected membership directly by these sets and the variant's order, independently of the Odin clip algorithm. Probe at the event point or (3,3) for nonpositional actions after each step. Choose commit variants, positional events, cancel, deactivate and focus requests 0 through 3 nondeterministically. Deactivation and activation are separate actions and the active flag is a column compared on every row: while inactive, pointer and focus input emits nothing and acquires no owner, commits still apply and hits stay geometric. The runner also writes out the interval commit(3), deactivate, commit(1), move(3), focus(2), activate, move(3). Include a rejected commit action with duplicate IDs.

Check these invariants in safe using the previous state and input to constrain outputs independently of the update procedures.

1. C is absent or registered. F is absent or registered and focusable. Neither ever names a blocker. IDs are unique among targets.
2. Hit equals the highest eligible target unless occluded. It belongs to every ancestor clip. A disjoint clip cannot hit. Adding decoration leaves the winner unchanged.
3. Only an uncaptured successful Down acquires C. While captured, Move and valid Up go only to the old owner. Up, Cancel, removal and deactivation clear C. Exactly one terminal effect occurs for a live capture on those transitions, never both Up and Cancel. No terminal effect occurs without a live capture.
4. Focus changes only by the specified transitions. Blur precedes replacement focus. Cancellation alone preserves F. Removal effects name old IDs, even though those IDs may no longer be live. Rejected commits preserve scene, C and F and emit nothing.
5. Effects fit three slots, have no duplicate terminal notifications and agree in order with the table. Check decoration by including it above targets in the Odin fixtures while omitting it from the model's winner calculation.

In the test-only runner import ../../vendor/raven/quint-odin as q and the parent ui package. Follow vendor/raven/replay/main.odin's q.Model pattern with selector op. Start a fresh owner per trace. Validate init first and decode bounded inputs with q.integer. Reject unknown operations, bad arguments and malformed expectations. Drive real builder and dispatch procedures solely from op and argument. Compare actual variant, history, hit, capture, focus and every effect slot on **every** row including init. Never restore state from expected columns. Report path, step and differing fields, clean up before nonzero exit and release temporary storage between traces.

### Verification plan

From the checkout root, run in the foreground. Keep all generated files, temporary output and full per-command logs under .raven. Record command, final exit code, absolute log path, seed and emitted ITF directory. Require complete logs and successful exits. These are planned checks for the implementation.

```sh
odin version
odin test ui -out:.raven/ui_tests
.raven/raven quint check ui/scene.qnt
RAVEN_RUNNER=ui/replay .raven/raven quint test ui/scene.qnt safe 50 40 42
```

Repeat failing ITF files with the same runner and `.raven/raven quint replay`. Verify a deliberately wrong expected winner fails. Sampling gives bounded evidence only. For exhaustive bounded checking, run `.raven/raven quint verify` with TLC, invariant safe and a four-step bound from a private directory under .raven using an absolute spec path and locally available tools. Keep backend outputs there. Report unavailable dependencies or unsafe output paths to the coordinator.

Odin tests must also cover the following cases outside sampled traces.

- Check command order and clip snapshots after nested pops, touching versus disjoint clips, transparent blockers, shared edges, zero sizes, negative origins and sizes, NaN and both infinities in every input field, overflow and fractional f32 endpoints.
- Press B at (3,3), reorder to BA, move outside, release over A. Expect only B's Up and retained B focus. Repeat with removal, duplicate Down, repeated Cancel, late Up and nonfinite Up. Check focus transfer to A during capture, loss of focusability and deactivation with different owners.
- Force growth and allocation failure, invalid push, root pop, unfinished clips and duplicate IDs. Verify rollback, rebuild and teardown with a tracking allocator. Exercise two windows with equal numeric IDs for isolation.

## Coordinator verification scope

Use ui/Geometry.lean to prove that an integer point belongs to the
intersection exactly when it belongs to both intervals, separately for
closed and half-open intervals, including disjoint and touching cases.
This does not prove floating-point semantics. Test those boundaries in Odin.
Use ui/scene.qnt and ui/replay for the capture and focus contract.
Run mise run test:ui or leave the commands for coordinator verification.
