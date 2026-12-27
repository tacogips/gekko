# Bridge implementation record

## Files

| File | Purpose |
| --- | --- |
| `bridge/bridge.odin` | `command_quad` (pure endpoint conversion) and `project` (count scan, then forward write scan, `Short_Output` writes nothing). |
| `bridge/demo/model.odin` | AppKit-free demo model: persistent IDs (two focusable targets A and B, draggable card), blocker strip, focus outline, clip panel, drag anchor, effect sink, input entry points, `model_build` (begin, check every result, balance clips, commit, publish, then deliver), `model_frame`, `model_close`. |
| `bridge/bridge_test.odin` | Windowless tests (CPU geometry and simulated input only; no AppKit window, no GPU, no launch). |
| `bridge/demo/main.odin` | Demo on `window.run`: init/close/resize/pointer/focus/draw hooks and the `--smoke` script. The window package owns the native shell, submission and drain. |
| `bridge/Bridge.lean` | Lean core proof of the list invariant. |

The existing `ui/`, `metal/` and shader interfaces are unchanged.

## Decisions beyond the design

- Interaction logic lives in `demo/model.odin`; `demo/model_test.odin` tests drag, capture, focus and cancellation, and `demo/demo_test.odin` runs the hooks on the window package's fake backend.
- `Cancel` restores the drag card to the last published origin. `published_card` advances only when the committed scene contains the card, so a removal commit reverts to the last scene where the card existed.
- A rejected rebuild (`Build_Error.Frame` or `Bad_View`) leaves the previous committed scene, capture and focus, and `model_frame` still projects that scene. `dirty` stays set.
- `command_quad` stores the preclipped rectangle in both `bounds` and `clip`, widening endpoints individually (`f64(hi) - f64(lo)`).
- Window pointer events already arrive in top-left logical points; the demo narrows them to f32.

## Lean proof (`bridge/Bridge.lean`)

`write_eq` (writer with prefix equals `acc ++ filterMap emit`), `indices_sublist`, `output_strictly_increasing`, `written_le`, `count_eq`, `count_matches_write`, `short_needs_count`, and span facts `clip_membership`, `clip_idempotent`, `nested_clip`. Lean core only; no `sorry`.

## Correction pass (bridge/review.md findings 1-6)

History: items 1 to 3 and 5 describe the former MTKView demo, which `window.run` has replaced.

The native demo and bridge passed the checks in [tests.md](tests.md).

1. **Ownership and teardown** (`demo/main.odin`): the window delegate is stored on `App` and released. Startup checks every allocation (model, renderer, block, view class, window, view, delegate, timer) and `teardown` unwinds whatever exists. `renderer_init` errors are freed with `delete`. The view delegate is detached with `MTK.View_setOdinDelegate(view, nil)`. Teardown order: stop callbacks, pause and detach the view, invalidate the timer, clear window delegate and content view, `model_close` with the sink live, wait for all GPU handlers, `renderer_destroy`, then release delegate, view and window in reverse order and release the owned blocks. This mirrors `metal/demo/main.odin`.
2. **Loop stop**: idempotent `stop_loop` sets `running=false`, pauses and detaches the view, calls `stop` and posts an `ApplicationDefined` event. `fail` and `windowWillClose` both use it.
3. **Drawable and GPU errors**: nil or mismatched textures, zero pixel extent, infinite or collapsed bounds, and `Bad_View`/`Closed` builds skip the frame instead of failing. A completion block records status and the `NSError` text atomically; `check_gpu` reports it and teardown waits for `finished >= submitted`.
4. **Candidate isolation** (`model.odin`): `model_build` rejects non-finite or f32-overflowing extents up front, uses a local candidate card, and writes `m.card`/`m.card_placed` only after `commit_frame` succeeds.
5. **Coordinates and encodings**: `event_point` uses `convertPoint_fromView(loc, nil)`; BOOL methods use `"B@:"`; `class_addMethod` results are checked; `makeFirstResponder` is typed.
6. **Tests and hygiene**: added `focus_transfers_between_targets`, `removal_of_captured_focused_target_cancels_before_blur`, `positive_viewport_origin_keeps_absolute_coordinates`, `success_leaves_destination_tail_untouched`, `hover_does_not_move_the_card` and `rejected_viewport_leaves_card_state_untouched`. `command_quad` is `@(private)`.

### `--smoke`

The default launch stays interactive. With `--smoke` an `NSTimer` (50 ms) drives the script and a 20 s deadline fails it. Events are real `NSEvent`s from `+[NSEvent mouseEventWithType:...]`, converted to window coordinates with `convertPoint:toView:nil`, and sent only to the demo view (`window.send_synthetic_mouse`) with `mouseDown:`, `mouseDragged:` and `mouseUp:` (never posted to the application queue).

1. Wait for a frame that completed on the GPU.
2. Press and release the center of target A. Focus and capture are checked, then a completed frame with the outline (9 quads) and focus on A.
3. Press the card, drag to a point below the original card (outside it, inside the panel), check capture is held, release.
4. Wait for a completed frame whose published card origin and projected card quad (clipped by the panel) match the expected values within 0.01 points.
5. Close the window; `windowWillClose` stops the loop. Exit 0 means every step was observed.

See [verification results](tests.md).
