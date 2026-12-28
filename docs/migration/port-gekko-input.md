# Pinch, secondary and middle buttons, cursor shapes

Design for slice `port-gekko-input`, base `1996114`. The joined run passed all 11 focused tests and detected all four mutations. Live trackpad and cursor acceptance remains open.

## Current gap

| Fact | Evidence |
| --- | --- |
| The view class registers the left button, movement and the wheel. It has no `rightMouse*`, `otherMouse*`, `magnifyWithEvent:` or `cursorUpdate:`. | `window/classes.odin:119` |
| `Hooks` has `pointer` and `scroll`, nothing for the other buttons or a pinch. `Pointer_Kind.Down` is the primary button. | `window/types.odin:155`, `window/types.odin:88` |
| `responder_input` can decode these events, but only for a host that adds the native methods itself. It reports only whether a pinch began, not how it ended. | `window/responder_input.odin:22` |
| Synthetic input covers left mouse, scroll and key. | `window/synthetic.odin:29`, `:93`, `:153` |
| No code sets a cursor. The tracking area is `ActiveAlways`, and AppKit does not send `cursorUpdate:` to such an area. | `window/backend.odin:467` |

**Hosts already add these methods.** Two Emaki windows (`odin/diagram_window/extra_input.odin`, `odin/strip_window/native.odin`) add them in their `Class_Installer` and reject the class if `class_addMethod` refuses. If Gekko added its own first, those windows would no longer open. Gekko must therefore add its methods **after** the installer and keep any method the installer supplied.

Bukko has no such native code. It uses the `pointer` and `scroll` hooks, so the hooks below are all it needs.

## User journey

In a reader, two fingers zoom the page about the pointer. A secondary click opens the host's menu, and a middle drag pans. The pointer is an I-beam over text, a hand over a link, a resize arrow over the divider and a closed hand while panning. It is an arrow again when it leaves, or when the window hides or closes.

## Public API

```odin
// window/gesture.odin (no Apple import)
Pinch_Phase :: enum u8 {None, Began, Changed, Ended, Cancelled} // None: the device reports no phase
Pinch :: struct {
	phase:     Pinch_Phase,
	x, y:      f64, // as Pointer
	change:    f64, // since the previous event; multiply the zoom by 1+change. Finite, may be <= -1
	modifiers: Modifiers,
	flags:     u64,
}

// window/buttons.odin (no Apple import)
Mouse_Button :: enum u8 {Secondary, Middle}
Button_Event :: struct {
	button:  Mouse_Button,
	pointer: Pointer, // kind is Down, Drag or Up
}

// window/cursor.odin (no Apple import)
Cursor :: enum u8 {Arrow, Text, Pointing_Hand, Resize_Horizontal, Resize_Vertical, Open_Hand, Closed_Hand}
Cursor_Region :: struct {x, y, width, height: f64, shape: Cursor} // top-left logical points, half open
MAX_CURSOR_REGIONS :: 64
set_cursor         :: proc(w: ^Window, shape: Maybe(Cursor)) -> bool     // wins over regions until nil
set_cursor_regions :: proc(w: ^Window, regions: []Cursor_Region) -> bool // copied; replaces all; the last match wins
current_cursor     :: proc(w: ^Window) -> Cursor                         // the shape decided for this window

// window/gesture_darwin.odin, window/buttons_darwin.odin: synthetic input for this window only
send_synthetic_pinch  :: proc(w: ^Window, phase: Pinch_Phase, x, y, change: f64, modifiers: Modifiers = {}) -> bool
send_synthetic_button :: proc(w: ^Window, button: Mouse_Button, kind: Pointer_Kind, x, y: f64) -> bool
```

At the end of `Hooks`, both optional:

```odin
	pinch:  proc(w: ^Window, user: rawptr, event: Pinch),
	button: proc(w: ^Window, user: rawptr, event: Button_Event),
```

At the end of `Backend`: `cursor: proc(b: ^Backend, w: ^Window, shape: Cursor) -> bool`. It is optional; false means not shown.

## Behaviour

**Events.** With a hook, Gekko consumes the event. Without one it calls MTKView's own implementation with the same arguments, which is what happens today. Buttons 3 and above always go there. An unbound view does nothing. A stopped window drops the event. Control-click is not translated: it arrives in whichever hook AppKit routes it to, with `.Control` set.

**Pinch phase** from the `NSEventPhase` bits, first match: cancelled 16, ended 8, began 1, changed 4, no bits `None`. Only stationary (2) or may-begin (32) carry no change and are not delivered. A nonfinite point or change drops the event, as for scroll.

**Cursor.** One decision, `cursor_resolve`:

1. pointer not inside: `Arrow`
2. a shape set with `set_cursor`: that shape
3. the last region containing the point: its shape
4. otherwise `Arrow`

`inside` follows events of all buttons: Enter sets it, Leave clears it, Drag keeps it (a drag may go outside), and Move, Down and Up set it to whether the point is in the current metrics (true if none are published). The position is recorded before the host hook, the shape applied after it. Both setters apply at once, so a scroll under a resting pointer updates too.

The native cursor is touched only when the wanted shape differs from the last one applied, or when AppKit sends `cursorUpdate:`. A window that never asks for a shape stays at `Arrow` and makes no native call at all.

**Restored** to the arrow on leave, in `window_stop` (every way out of Live), and when the health tick finds the window `Hidden` while a shape is shown, because AppKit may send no exit then. After `Hidden`, the next Enter or Move decides again.

**Hidden and unattended sessions** decide the same way, visible in `current_cursor`, but never change the system cursor: the unattended backend has no `cursor` entry, and `ak_cursor` refuses in a `WINDOW_HIDDEN_PRESENTATION` build. It also refuses every shape but `Arrow` during a synthetic event, since the user's real pointer is elsewhere.

**Synthetic input.** The button proc builds an NSEvent and sends it to the view's method. AppKit's constructor takes no button number, so the middle button is read from `ns.synthetic_button` when the event is `ns.synthetic`. No public constructor makes a magnify event, so the pinch proc calls `window_deliver_pinch` directly, as targeted scroll does. A call-scoped flag suppresses system cursor changes during pinch injection. The native decoder is covered separately.

## Ownership and failure

- `Cursor_State` lives by value in `Window` and holds the regions. Nothing is allocated; `window_begin` clears it.
- `ns.cursor_area` is a second tracking area (`CursorUpdate`, `ActiveInKeyWindow`, `InVisibleRect`), made on the first native shape other than `Arrow`. The session owns its +1; `ak_detach` removes, releases and clears it. If it cannot be made, shapes still change on pointer events. `NSCursor` objects are borrowed system singletons.
- The setters return false and change nothing if the window is nil or not Live, for more than 64 regions, or if a region has a nonfinite value or sum, or an extent that is not positive. Main thread only, like every other control.
- A method that can be neither added nor found locally on the class rejects the class with `.Method`.

## What callers must do

- Call `set_cursor_regions` again after layout or scrolling. With many links, hit-test in `pointer` and call `set_cursor` instead.
- For a pan, `set_cursor(w, .Closed_Hand)` on press and `set_cursor(w, nil)` on release.
- Call from the `resize` hook or later; the `init` hook is too early.
- Ignore or clamp `change <= -1`. A window can close between Began and Ended.
- An installer that adds one of the methods keeps it, and the matching Gekko hook then stays silent. Drop the method to migrate.

## Tests

| Test | Expected, from |
| --- | --- |
| `pinch_phase_table` | All 64 combinations of the six bits, against the priority list above |
| `pinch_reads_a_native_event` | A stand-in class answering `phase`, `magnification` and `modifierFlags` with literals |
| `extra_hooks_deliver_and_stop` | Each hook once per event with the same values, `pointer` never; nothing after `request_close` |
| `buttons_keep_the_name` | A real view (`initWithFrame:`), each button and kind through the synthetic proc; the point given returns |
| `extra_events_without_a_hook_go_on` | Same view with a recording `nextResponder`: one call without a hook, none with it |
| `installer_keeps_its_own_methods` | An installer adding all seven event methods as Emaki does is accepted, and its methods stay |
| `cursor_resolve_table` | Hand-written cases: region edges (x included, x+width not), overlap, request over region, outside |
| `cursor_sequences` | All sequences of five events from Enter, Leave, Move in, Move out, Drag out, Up out, against a small oracle |
| `cursor_is_restored` | Fake calls are exactly `Text, Arrow` for leave, stop, failure and Hidden; no call if unused |
| `cursor_refuses_bad_input` | NaN, infinity, zero extent, overflow, 65 regions, nil, stopped: false and the old regions still answer |
| `cursor_unattended_decides_only` | `current_cursor` is `Text`, the fake heard nothing |

Mutation controls: register before the installer (`installer_keeps_its_own_methods`); drop the restore in `window_stop` (`cursor_is_restored`); first region wins (`cursor_resolve_table`); no call to MTKView without a hook (`extra_events_without_a_hook_go_on`). No Lean or Quint: the state is small and the sequence test covers it exhaustively.

## Implementation instructions

1. `types.odin`: append the two hooks, `Backend.cursor` and `Window.cursor: Cursor_State`. `appkit.odin`: append `synthetic_button: int` and `cursor_area: ^AK.TrackingArea` to `Native_State`.
2. `gesture.odin`: types, `pinch_phase(bits: u64) -> (Pinch_Phase, bool)`, `window_deliver_pinch` shaped like `window_deliver_scroll`.
3. `buttons.odin`: types and `window_deliver_button`, which tracks the cursor before the hook and syncs after it.
4. `cursor.odin`: `Cursor_State {inside, x, y, request, regions, count, shown, native}`; `shown` is the decision, `native` the last shape a backend accepted. Procs: `cursor_resolve`, `window_cursor_track(w, kind, x, y)`, `window_cursor_sync(w, force := false)` (needs `deliverable`), `window_cursor_poll` (samples `b.visibility`, if present, only while `native != .Arrow`; `Hidden` clears `inside`), and `window_cursor_end` (clears the state, applies `Arrow` if `native` differs, calls nothing else).
5. `cursor_darwin.odin`: `ak_cursor` (main thread, the refusals above, the area, then `set`), `ak_cursor_unwatch`, `imp_cursor_update` (calls MTKView while `cursor_area` is nil, else syncs with force). Use `resizeLeftRightCursor` and `resizeUpDownCursor`.
6. `gesture_darwin.odin`: `read_pinch(event, x, y)`, `imp_magnify`, the synthetic proc, and `super_event(self, sel, event)`, which looks up MTKView's implementation of `sel` and calls it. `buttons_darwin.odin`: a table of the six selectors, one `imp_button`, `read_pointer` for the point, the synthetic proc (Down, Drag and Up only; restore `ns.synthetic` and the button with `defer`), and `add_extra_input(c, super)`. When `class_addMethod` refuses, accept only if the class's implementation differs from `super`'s. Every imp restores a context and uses an autorelease pool.
7. `classes.odin`: call `add_extra_input` after the installer block and before `verify_text_client`; on failure dispose, `.Method`.
8. `session.odin`: `window_cursor_track` before and `window_cursor_sync` after the host call in `window_deliver_pointer` (inside the dispatch, also with a nil hook); `window_cursor_end(w)` after `window_frame_clock_end(w)` in `window_stop`.
9. `backend.odin`: `cursor = ak_cursor` in the AppKit, resident and retained backends, not the unattended one; `ak_cursor_unwatch(w)` in `ak_detach`; `window_cursor_poll(w)` after `window_visibility_poll` in `ak_health_tick`.
10. `fake.odin`: record accepted shapes in a fixed array with a count, not in the ledger.
11. Tests in `gesture_test.odin`, `buttons_test.odin`, `cursor_test.odin`. The gate in `tests/gekko_input/check.py` vets the window test build, selects 11 tests by name, applies 4 controls on private copies and checks that sources are unchanged. The harness uses hidden presentation.
12. A short README section beside `Hooks.visibility`. Lines for `mise.toml` and `check-runner.toml` go to the notes only.

```toml
[tasks."verify:gekko-input"]
description = "Verify pinch, secondary and middle buttons and cursor shapes without a window: vet output, tests and mutation controls"
depends = ["build:raven"]
env = { MTL_DEBUG_LAYER = "1" }
run = "python -B tests/gekko_input/check.py"
```

Also add it to `[tasks.test]` `depends` and the `wait_for` of `verify:window-text`; in `check-runner.toml` it needs `reads = ["."]`.

## Left open

- The real trackpad, the visible cursor and control-click routing need a person or a screen test. No check here proves them.
- Buttons 3 and above, rotation, smart zoom and custom cursor images. Hiding the cursor.
- Gekko gaps: none for Bukko. Duplicate code: both Emaki files above can drop their native methods for these hooks after a pin update.
