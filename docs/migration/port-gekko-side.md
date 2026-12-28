# Docked side view and content replacement
Slice `port-gekko-side`, package `window`, base `1996114`. The joined run passed all 11 focused tests, the unattended Metal readback, and all six mutation controls. Bukko paths are relative to its `odin/`. "Side" is the second view's session,
"content" the window's own.
## 1. Current gap
| Fact | Evidence |
| --- | --- |
| A session has one view, and the opaque plan makes it the content view itself. | `window/appkit.odin:50` (`Native_State`), `window/backend.odin:446-456` |
| Every frame checks that hierarchy: exact content view, exact subview count, a hit at the root's centre. A second view fails the run. | `bd_verify`, `bd_hit_reaches_view` in `window/backdrop_darwin.odin`; called by `ak_frame_begin` |
| Bukko's chat pane is a borderless child `NSPanel` with its own class, key handling and focus calls. | `library_app/cmd/right_pane_darwin.odin:29-140`, `pane_front`; `reader_window/side.odin` |
| Hooks and user are set once, in `window_begin`. Another document means the end of `run` and a new window. | `window/session.odin` `window_begin`; `library_app/cmd/run.odin` `read_pdf` loop |
| Bukko's five windows use five installers, so one view class cannot serve them all. | `library_window/host.odin:1617`, `reader_window/host.odin:1161`, `split_window/window.odin:63`, `canvas_window/host.odin:853`, `formatted_window/window.odin:50` |
| Bukko finds a session with `bound_window(window->contentView())`. | `library_app/cmd/code.odin:210`, `split.odin:311` |

The last two rows decide much: a replacement can exchange the view, and the content view changes only once a side opens.
## 2. User journey
A reader opens chat at the right edge: the page narrows, both are drawn, Tab moves between them and the divider resizes them. Opening another book changes the page in the same window. If it cannot be
opened, the old page is still there and still works.
## 3. Side view: public API (`window/side.odin`)
```odin
Side_Edge :: enum u8 {Right, Left}; Side_Target :: enum u8 {Content, Side}
Side_Entry :: enum u8 {Direct, Forward, Backward} // how the keyboard focus last arrived
Side_Rect   :: struct {x, y, w, h: f64} // top-left points of the whole content area
Side_Layout :: struct {content, divider, side: Side_Rect, fits: bool}
Side_Error  :: enum u8 {None, Not_Main_Thread, Not_Live, Busy, Already_Open, Unsupported, Bad_Config, Failed}
Side_Config :: struct {
	edge: Side_Edge, width, min_width, content_min, divider: f64, // width > 0; the others default to 200, 320 and 6
	divider_color: [4]f32, overlay, hidden, focus: bool, // zero alpha: separatorColor; overlay: the content keeps its full width
	key_mode: Key_Mode, installer: Class_Installer, backend: ^Backend, // backend: tests only, required with a fake host
	moved:  proc(side: ^Window, user: rawptr, width: f64, done: bool), // divider drag; done at release
	closed: proc(user: rawptr, result: Result), // last call; `user` may be freed from here on
}
side_open  :: proc(w: ^Window, c: Side_Config, h: Hooks, user: rawptr) -> (side: ^Window, err: Side_Error, why: Failure)
side_close :: proc(side: ^Window)                                    // hides at once, ends on a later tick
side_show  :: proc(side: ^Window, shown: bool, focus := false) -> bool // a hidden session stays alive
side_set   :: proc(side: ^Window, width: f64, overlay: bool) -> bool
side_frame :: proc(w: ^Window) -> (Side_Layout, bool)                // takes either handle, as do the next three
side_focus :: proc(w: ^Window, to: Side_Target) -> bool
side_focus_next :: proc(w: ^Window, backward := false) -> bool
side_entry :: proc(w: ^Window) -> Side_Entry                         // read it in the focus hook
side_of    :: proc(w: ^Window) -> ^Window                            // nil without an open side
```
**The side is a second `Window` session** in the same native window, with its own MTKView, renderer, GPU counters, health timer and hooks. Every call that takes a `^Window` (`request_display`, `ime`,
`accessibility`, `frame_clock_start`) works on it. Native controls may be subviews of its `Native.view`. Once a side is replaced, its `moved` and `closed` callbacks receive the new content user.
- **Layout.** `avail = W - divider`, `want = max(width, min_width)`. Docked: `side = max(min(want, avail - content_min), min(min_width, avail/2))`, content gets the rest. Overlay: `side = min(want,
  avail - 1)`, content is `W`. The side is floored to whole points. `avail < 2`: `fits = false`, side hidden. The wanted width survives a small window. Content hears its new size through its normal
  `resize` hook.
- **Drag.** The wanted width follows the pointer, clamped to `[min_width, max(min_width, avail - content_min)]`.
- **Keyboard.** With a visible side, a Tab or Shift+Tab Down that the `key` hook did not consume moves to the other view and counts as consumed. `.Text_Client` views do not use that hook for keyDown:
  they call `side_focus_next`. A hidden or closed side that had the focus gives it to the content.
- **Allowed** while the content is Live, or inside its `init` hook (then the first metrics are already narrow; `focus` is ignored). `.Busy` in a draw or resize hook of either view, or during a
  composition on the first open. `.Unsupported` for retained and resident sessions. `close_request` and `unattended_service` in the side's hooks are `.Bad_Config`.
- The side is always opaque. After the first open the content view is a container until the window ends: use `native_view(w)`.
## 4. Replacement: public API (`window/replace.odin`)
```odin
Replacement :: struct {
	hooks: Hooks, user: rawptr, key_mode: Key_Mode, installer: Class_Installer,
	prepare: proc(w: ^Window, user: rawptr, renderer: ^gm.Renderer) -> bool, // optional, fallible; old content intact
	refused: proc(w: ^Window, user: rawptr, why: Replace_Refusal),           // required
}
Replace_Error :: enum u8 {None, Not_Main_Thread, Not_Live, Busy, Bad_Hooks, Unsupported}
Replace_Refusal :: enum u8 {Rejected, Timed_Out, Stopped, View, Close_Hook}
replace_content :: proc(w: ^Window, r: Replacement) -> Replace_Error // never swaps inside this call
replace_pending :: proc(w: ^Window) -> bool
```
`Reason` gains `.Replaced` at its end. The order, always on a health tick or unattended turn, at depth zero, outside draws:
1. Accepted: new frames are held; the old content still gets input. The tick is moved forward, so the wait is short.
2. Wait until no submission is outstanding, no sheet or modal window is up, and no close or quit question is open. After `DRAIN_DEADLINE_NS`: `refused(.Timed_Out)`.
3. Make every fallible thing first: the new view and tracking area if `key_mode` or `installer` differ (`.View`), room in the close registry and the application delegate (`.Close_Hook`), then
   `prepare` (`.Rejected`).
4. Point of no return: stop the frame clock, old `quiesce(.Replaced)`, old `close(.Replaced)`, clear a leftover capture. The old owner may free from the end of its `close`.
5. Exchange view, hooks and user; reset deferral, visibility, focus and close state; call the new `init`, then `resize` with the current size, then `focus` if the view has it. Draw once in the same
   turn.

**Every refusal before step 4 leaves the old content whole** and drawing again. After `.None` exactly one of these happens: `refused` once, or the new `init` is entered. `init` runs after the old
`close` because both may bind the one view (`ime.attach` refuses a second session, `ime/appkit.odin:159`). So a rejecting `init` ends the window with `.Init_Rejected`: put work that can fail in
`prepare`. Work that `prepare` made is freed by `refused`. A stop in the old `quiesce` or `close` gives `refused(.Stopped)`, and the old `close` is not called again.

Kept: native window, frame, full screen, title, appearance, renderer, side view, GPU counters. `Frame.sequence` therefore goes on and does not restart at 1. A held button or key belongs to the old
content: the new one hears no Drag, Up or repeat before its own first Down. A pinch in progress is held the same way: the new content hears no `Changed`, `Ended` or `Cancelled` before its own `Began`. Phase `None` has no sequence and always passes. The call also works on a side handle.
## 5. Ownership and failure
| Thing | Owner and end |
| --- | --- |
| Side `Window` | allocated by `side_open` with `context.allocator`, kept in `w.side.pane`, freed after its drain and `closed` |
| Side `user` | caller, until `closed`; if `side_open` fails, until it returns (`close` ran if `init` was entered) |
| Container, divider | content session, +1 each; the divider goes with the side, the container with the `.View` slot |
| Native window seen by the side | borrowed: the side ends before the content unwinds, and its backend never closes or releases it |
| Replaced view | released after the exchange, never inside its own draw callback |
- A side that fails (draw, GPU) ends alone with its `Result` in `closed`. A stopping window stops its side, drains and closes it first, then runs its own `quiesce` and `close`.
- A side is finished only at depth zero of both sessions, with no modal window up and no GPU work outstanding. Gekko owns the splitter cursor. A generic cursor API and rich scrolling text from Bukko’s audit remain open.
## 6. Files
New: `window/side.odin`, `side_darwin.odin`, `side_test.odin`, `replace.odin`, `replace_darwin.odin`, `replace_test.odin`; `tests/gekko_side/check.py`, `tests/gekko_side/consumer/main.odin`. Lines in
shared files:

| File | Change |
| --- | --- |
| `types.odin` | `.Replaced`; `Window.side: Side_State`, `.replace: Replace_State`, `.resident: bool` |
| `session.odin` | `window_stop`: `window_side_stop(w)` after the clock ends. `window_health_tick`: `window_side_pump(w)`, `window_replace_step(w)` after the poll. `window_frame_cycle`: idle while a replacement waits or the side is not visible, as a separate test after the startup guard, whose condition stays as at base because `tests/geometry_startup/check.py` mutates it. Pointer, button, pinch and key delivery: the held-input filter; key: `side_tab` if not consumed. `window_run_session`, before the unwind: `window_replace_end(w)`, `window_side_end(w)` |
| `classes.odin` | `imp_geometry`: `side_relayout(w)` first; `focus_sync`: also the side |
| `backend.odin` | view settings moved into `ak_view_setup(w, view) -> bool`, used three times; `.View` release drops the container |
| `backdrop_darwin.odin` | `bd_verify`: container and two more subviews; hit point at the centre of the uncovered part of the content view |
| `unattended_darwin.odin` | in the turn: `window_side_pump`, `side_unattended_turn`, `window_replace_step` |
| `resident_driver.odin` | `d.w.resident = true` after `window_begin`; code 4 denotes replacement, and the resident stop decoder refuses it |

No Lean or Quint: the layout is one short formula with a table, and the replacement has five stop points, all enumerated by a test.
## 7. Acceptance tests (fake backend; expected values worked out by hand from section 3)
1. `side_layout_table`, `W, H, width, min, content_min, divider` = `1000, 700, 320, 240, 400, 6`: content 0..674, divider 674..680, side 680..1000; left edge: 0..320, 320..326, 326..1000. `W` 700,
   600, 400 give side 294, 240, 197. Overlay at 500: side 180..500, content 500. `W` 7 does not fit. Going back to 1000 gives 320 again.
2. `side_drag`: from x 677 to 577 gives 420, to 300 gives 594, to 990 gives 240; `moved` has `done` once, at the release.
3. `side_session`: both draw, each with its own user and counters; a failed side draw leaves the content Live; `closed` once.
4. `side_ends_first`: stop with side work outstanding. Ledger: side quiesce, side close, `closed`, content quiesce, content close.
5. `side_keyboard`: unconsumed Tab moves with `Forward`, Shift+Tab with `Backward`; consumed or hidden: nothing moves.
6. `side_refusals`: every error of `side_open`, failure of each slot, and a failing allocator; the content is unchanged.
7. `replace_order`: with one frame outstanding nothing is called; after completion: prepare, old quiesce, old close, new init, resize.
8. `replace_refused_keeps_old`: each refusal; afterwards hooks, user, metrics and focus are the old ones and it draws again.
9. `replace_stop_points`: `request_close` in prepare, old quiesce, old close, new init, new resize. Each `init` has one `close`.
10. `replace_held_input`: Down, replace, Drag, Up, repeat: none arrive; the next Down and its Up do. Pinch `Began`, replace, `Changed`, `Ended`: none arrive; `None` and the next `Began`, `Changed`, `Ended` do.
11. `replace_twice_and_side`: a second call while pending is `.Busy`; A to B to A works; an open side hears nothing.
12. Native consumer, `Config.unattended`, no visible window: content red, side blue, read back in each draw; replace with another installer; window number, frame and title are equal before and after;
    the new view is an instance of the new class.

Mutation controls (each must fail the named test): drop the outstanding-work test in step 2 (7); run old `close` before `prepare` (8); omit `window_side_end` (4); remove `min(min_width, avail/2)` (1);
drop the held-input filter (10); drop the held-pinch filter (10).

Task for `mise.toml` (wanted lines go to the notes; also add it to `[tasks.test] depends` and to the `wait_for` of `verify:window-text`):
```toml
[tasks."verify:gekko-side"]
description = "Verify the docked side view and content replacement: fake-backend tests, an unattended native consumer and mutation controls"
depends = ["build:raven"]
env = { MTL_DEBUG_LAYER = "1" }
run = "python -B tests/gekko_side/check.py"
```
## 8. Implementation
1. Add the fields, `.Replaced` and `ak_view_setup`. Then `side.odin`: pure `side_layout` and `side_drag_width`, and `Side_State {pane, host: ^Window, config, wanted, total, shown, entry, drag,
   allocator}`.
2. `side_open`: validate, `new(Window)`, `window_begin`, `window_acquire_next` until `SLOTS_ALL`, `window_enter_init`. On failure run stop, unwind, cleanup, then free. `window_side_pump`: stopped,
   both idle, not modal: unwind once; when drained: cleanup, `closed`, free.
3. `side_darwin.odin`: `side_backend` reuses `ak_acquire`/`ak_release` for Renderer, Block and Timer, and all frame entries. Own `.View`: container, divider, view. Own `.Delegates`: a delegate object
   that is *not* the window's, needed by the clock and motion. Own detach, release, close and front (first responder only). `modal_busy` is `ak_modal_busy`; `close_now` stays nil, else
   `perform_close(side)` would close the window. The unattended variant takes that mode's frame entries, display and target release. `visibility`: `.Hidden` while not shown.
4. Container for the opaque plan: set `in_appearance` and clear `bound` while moving the content view, restore the first responder, then re-sync. Transmitting plans use `ns.root`; divider and side
   come after the MTKView. Convert to bottom-left only here.
5. Divider: an `NSView` subclass with mouse methods and `resetCursorRects`, bound to the side by an ivar as in `classes.odin`.
6. `replace.odin` as section 4; skip the main-thread test and native steps when `w.b.fake` (tests run on worker threads).
7. `replace_darwin.odin`: make view and tracking area; exchange with `setContentView:` or `replaceSubview:with:`; bind, set the delegate, renew `layer_id`; hurry the tick with `native_timer_ops.move`.
8. Tests, consumer, `check.py` modelled on `tests/motion/check.py` with `check_modes`. Run the type check after each edit.
## 9. Not proven and left open
- Visible exchange flicker, live resize of both views, overlapping Metal view order, and full-screen preservation require manual validation.
- Overlay: the content view lies under the side, and its tracking area may still report the pointer there. Which view's cursor shape wins, and whether the content hears Move under the side, needs a visible check.
- Each side compiles its own pipelines; sharing the renderer is left out. So are a second side, animation, a scrim (draw it from `side_frame`), an accessible splitter, and both features in resident
  and retained sessions.
- Bukko adoption remains open. Its audit identifies duplicate Objective-C class registration in Bukko’s panels and Emaki’s file window and drawing-window close guard. The docked API lets Bukko remove the child panel and its focus plumbing.
