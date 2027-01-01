# Full screen of a window

Slice `gekko-full-screen` started from `b7169d791f32cc22bf29ab956a39cfcab302e71b`.
The measurements in Sections 1 and 7 were taken during design. The implementation
is verified through `verify:full-screen` and `verify:formal`. Visible acceptance
and product adoption remain open.

## 1. Current gap

| Fact | Evidence |
|---|---|
| Every window is created titled, closable, resizable and miniaturizable, and its collection behavior is never set. The green button can therefore enter full screen. | `window/backend.odin:324` (read) |
| Such a window, never ordered, has style 15 and collection behavior 0 on macOS 26.5.2. | Measured |
| The delegate has no full-screen selector. It hears only the resize, screen and occlusion calls that come with the change. | `window/classes.odin:303-315` |
| No public call, hook or state mentions full screen. The only bit test is in the test fixture. | `window/types.odin`, `window/fixture/native.odin:283,316` |
| Bukko therefore ships only a `View` menu item that sends `toggleFullScreen:` up the responder chain. Escape and Control-Command-F do nothing. | Bukko `docs/migration/bukko-hand3.md`, sections 3.L and 7 |
| The SDK header says that `toggleFullScreen:` needs the Primary or Auxiliary behavior and otherwise "may simply do nothing". | `NSWindow.h:546` |
| The four will/did calls take a notification. The two failure calls take the **window**. | `NSWindow.h:861-883, 926-929` |

## 2. User journey

1. A reader window is open. Control-Command-F: the window goes full screen on the next turn.
2. The reader hides its toolbar when it hears `Entering` and keeps it hidden on `Yes`.
3. Escape first closes find, a selection or a popover. With nothing left to close, it leaves full screen.
4. The green button and a View menu item do the same. The reader hears the same calls.
5. A second key press during the animation is refused with `Busy`. The host can ignore it or beep.
6. macOS refuses the change: the reader hears `failed` with the state that holds, and restores its toolbar.
7. The window is closed in full screen or during the animation: it closes as today, and the host hears nothing more.

Host code:

```odin
case .Escape:
	if window.full_screen(w) == .Yes {
		return window.request_full_screen(w, .Leave) == .Accepted
	}
```

Bukko's wishes map to `full_screen(w) == .Yes` (`is_full_screen`) and
`request_full_screen(w, .Toggle) == .Accepted` (`toggle_full_screen`).

## 3. Rules

1. **Truth.** The state follows AppKit's delegate calls only, whoever started the change. A request never
   changes the state by itself.
2. **One request.** While a request is open, or while the state is `Entering` or `Leaving`, another request
   is **refused** with `Busy`. Nothing is queued: a kept Escape would undo an animation that the user may
   no longer remember.
3. **Accepted is never lost.** An accepted request ends in exactly one way: the state moves toward what was
   asked; or the hook hears `failed`; or the window stops. `failed` covers AppKit's failure calls, a window
   that may no longer enter when its turn comes, a change in the other direction, and
   `FULL_SCREEN_TICKS` (30) health ticks, about 3 s, without any delegate call.
4. **Never inside the caller.** `request_full_screen` only records. The health tick calls AppKit, at
   dispatch depth 0, outside draws, startup and text input. `replace_wake` moves that tick to the next turn
   of the run loop. So the request may be made in any hook, also in a draw. The timer runs in the default
   mode: during a live resize or an open menu the request waits.
5. **Never the wrong way.** `toggleFullScreen:` has no direction. Just before the call the native style bit
   is read. If it does not fit the request, there is no call and the hook hears `failed`.
6. **Hook.** Called on a change of state or a failure, at depth 0, with a valid context. Inside another hook
   the news waits for the next tick. Intermediate states can then be skipped; a failure is kept.
7. **Close.** `window_stop` drops the open request. After it there is no native call and no hook call.
   `full_screen` keeps the last state until `Closed`, so the close hook can save it. Closing is never delayed.
8. **Which windows.** Entering needs: Live, resizable, on screen, not minimised, and neither the None nor the
   Auxiliary behavior. Unattended, `nonactivating` and `utility_panel` windows answer `Unavailable`.
   Leaving needs only a Live window that is in full screen.
9. **Unchanged for others.** Without a request there is no native call and no read of the window. Without the
   hook the delegate calls only move the recorded state. The Primary behavior is added at the first request
   that reaches AppKit, and only if none of Primary, Auxiliary and None is set.

### With the existing rules

- **Resize.** The size comes as today through `windowDidResize:` and the frame cycle. `Yes` does not promise
  that the new size was already published; lay out from `resize`, not from `full_screen`.
- **Visibility and frame clock.** They follow the occlusion calls. A change of space can report `Covered`.
- **Side view.** A pane reads the state of its host window and may ask for a change. Only the host has the
  hook: `side_open`, and `replace_content` of a pane, refuse a hook there, as they do for `close_request`.
- **Replaced content.** State and open request belong to the window and survive. The new content is not told
  the state that its `init` can read, nor a failure from before. It hears the end of an open request.
- **Retirement and resident windows.** They use the same stop gate, detach and timer. After detach the
  delegate's slot is nil, so a late AppKit call finds no session.

## 4. Package boundary

Everything is in `window`. `window/full_screen.odin` has no import. `window/full_screen_darwin.odin` holds
the selectors and bits. No new dependency. Products need no AppKit call.

## 5. Public API

`Full_Screen`, `Full_Screen_Request`, `Full_Screen_Answer`, `Full_Screen_Change`, `full_screen`,
`request_full_screen` and `Hooks.full_screen`. `Backend` gets `full_screen` and `toggle_full_screen`; both are
required when the hook is set, except in unattended mode. `Full_Screen_Event`, `Full_Screen_Facts`,
`Full_Screen_State`, `window_full_screen_event` and `window_full_screen_content` are visible for the replay and fake backends, like
`window_frame_tick`.

### `window/full_screen.odin`

```odin
package window

// Full screen of the native window: what state it is in, one request at a time, and what the
// host hears. No Apple import: the backend supplies the facts and the toggle. The model is
// tests/full_screen/full_screen.qnt, the contract docs/migration/gekko-full-screen.md.

// Health ticks (0.1 s) that AppKit has to start a requested change. The replay builds with 3.
FULL_SCREEN_TICKS :: #config(FULL_SCREEN_TICKS, 30)

Full_Screen :: enum u8 {
	No,
	Entering,
	Yes,
	Leaving,
}

Full_Screen_Request :: enum u8 {
	Enter,
	Leave,
	Toggle,
}

// Accepted records a request for a later health tick.
Full_Screen_Answer :: enum u8 {
	Unavailable, // not Live, or a window that never goes full screen
	Busy, // a request is open or the window is on its way in or out: nothing was kept
	Already, // it is in the requested state
	Accepted, // AppKit is asked on a later turn, never inside this call
}

Full_Screen_Change :: struct {
	state:  Full_Screen, // as full_screen(w) reads now
	failed: bool, // a change since the last call did not happen
}

// What AppKit says about the window now.
Full_Screen_Facts :: struct {
	full: bool, // the style mask has the full screen bit
	can:  bool, // it may enter: resizable, on screen, not minimised, not excluded
}

Full_Screen_Event :: enum u8 {
	Will_Enter,
	Did_Enter,
	Will_Leave,
	Did_Leave,
	Enter_Failed,
	Leave_Failed,
}

Full_Screen_Ask :: enum u8 {
	None,
	Enter,
	Leave,
}

Full_Screen_State :: struct {
	now:    Full_Screen,
	told:   Full_Screen, // what the hook last heard
	ask:    Full_Screen_Ask, // the one open request
	sent:   bool, // the AppKit toggle selector was called for it
	failed: bool, // a failure the hook has not heard
	ticks:  int, // health ticks since it was sent
}

@(private)
full_screen_backend_ok :: proc(b: ^Backend, c: Config, h: Hooks) -> bool {
	return h.full_screen == nil || c.unattended || b.full_screen != nil && b.toggle_full_screen != nil
}

// No hook or startup callout of the window or its side view is on the stack.
@(private)
full_screen_quiet :: proc(w: ^Window) -> bool {
	// lifetime: the host owns its attached pane.
	p := w.side.pane
	return deliverable(w) && !callback_active(w) && !w.in_draw && (p == nil || !callback_active(p) && !p.in_draw)
}

// Ends the open request, if any. `failure`: a change did not happen. A request that ends in
// another state than the requested one failed too.
@(private)
full_screen_settle :: proc(s: ^Full_Screen_State, now: Full_Screen, failure: bool) {
	reached := true
	switch s.ask {
	case .None:
	case .Enter:
		reached = now == .Entering || now == .Yes
	case .Leave:
		reached = now == .Leaving || now == .No
	}
	s.failed = s.failed || failure || !reached
	s.now, s.ask, s.sent, s.ticks = now, .None, false, 0
}

@(private)
window_full_screen_tell :: proc(w: ^Window) {
	// lifetime: the session owns w and its full-screen state.
	s := &w.full
	if !full_screen_quiet(w) || s.told == s.now && !s.failed {
		return
	}
	change := Full_Screen_Change{s.now, s.failed}
	s.told, s.failed = s.now, false
	if w.hooks.full_screen == nil || !dispatch_begin(w) {
		return
	}
	defer dispatch_end(w)
	context = w.ctx
	w.hooks.full_screen(w, w.user, change)
}

// A delegate call of AppKit. Any order is accepted. Ignored after the stop gate.
window_full_screen_event :: proc(w: ^Window, e: Full_Screen_Event) {
	if w == nil || w.stopped || w.phase != .Live && w.phase != .Starting {
		return
	}
	// lifetime: the session owns w and its full-screen state.
	s := &w.full
	next: Full_Screen
	failure := false
	switch e {
	case .Will_Enter:
		next = .Entering
	case .Did_Enter:
		next = .Yes
	case .Will_Leave:
		next = .Leaving
	case .Did_Leave:
		next = .No
	case .Enter_Failed:
		failure = s.now == .Entering || s.ask == .Enter && s.sent
		next = .No if failure else s.now
	case .Leave_Failed:
		failure = s.now == .Leaving || s.ask == .Leave && s.sent
		next = .Yes if failure else s.now
	}
	if next != s.now || failure {
		full_screen_settle(s, next, failure)
	}
	window_full_screen_tell(w)
}

// The health tick: asks AppKit for an accepted request, gives up one that AppKit never
// started, and tells what could not be told inside another hook.
@(private)
window_full_screen_step :: proc(w: ^Window) {
	// lifetime: the session owns w and its full-screen state.
	s := &w.full
	if !full_screen_quiet(w) {
		return
	}
	if s.ask != .None && !s.sent {
		facts := w.b.full_screen(w.b, w)
		if facts.full == (s.ask == .Leave) && (facts.full || facts.can) {
			s.sent, s.ticks = true, 0
			w.b.toggle_full_screen(w.b, w) // may call the delegate, and so the hook, at once
		} else {
			full_screen_settle(s, s.now, true)
		}
	} else if s.sent {
		s.ticks += 1
		if s.ticks >= FULL_SCREEN_TICKS {
			full_screen_settle(s, s.now, true)
		}
	}
	window_full_screen_tell(w)
}

// The stop gate: an open request dies with the window. The last state stays readable.
@(private)
window_full_screen_end :: proc(w: ^Window) {
	// lifetime: the session owns w and its full-screen state.
	s := &w.full
	s.ask, s.sent, s.ticks, s.failed = .None, false, 0, false
}

// New content starts from the state its init hook can read.
window_full_screen_content :: proc(w: ^Window) {
	w.full.told, w.full.failed = w.full.now, false
}

// ---- public controls (main thread) ------------------------------------------------

// The state of the native window, for a side view that of its host. It follows AppKit, whoever
// started the change. After close was requested it keeps the last state, so that the close hook
// can save it; No for a nil or closed window.
full_screen :: proc(w: ^Window) -> Full_Screen {
	// lifetime: the session owner keeps the host alive while its pane is attached.
	host := side_host(w)
	if host == nil || host.phase == .New || host.phase == .Closed {
		return .No
	}
	return host.full.now
}

// Asks for a change. Callable inside every hook, also a draw.
request_full_screen :: proc(w: ^Window, want: Full_Screen_Request) -> Full_Screen_Answer {
	if w == nil || !side_on_thread(w) || !deliverable(w) {
		return .Unavailable
	}
	// lifetime: the session owner keeps the host alive while its pane is attached.
	host := side_host(w)
	c := host.config
	if !deliverable(host) || c.unattended || c.nonactivating || c.utility_panel ||
	   host.b.full_screen == nil || host.b.toggle_full_screen == nil {
		return .Unavailable
	}
	// lifetime: the host session owns its full-screen state.
	s := &host.full
	if s.ask != .None || s.now == .Entering || s.now == .Leaving {
		return .Busy
	}
	enter := want == .Enter || want == .Toggle && s.now == .No
	if enter == (s.now == .Yes) {
		return .Already
	}
	if enter && !host.b.full_screen(host.b, host).can {
		return .Unavailable
	}
	s.ask = .Enter if enter else .Leave
	s.sent, s.ticks = false, 0
	replace_wake(host)
	return .Accepted
}
```

### `window/full_screen_darwin.odin`

```odin
#+build darwin
#+private
package window

// AppKit side of full screen (decisions: full_screen.odin). Main thread only.

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"

STYLE_RESIZABLE :: NS.UInteger(1 << 3)
STYLE_FULL_SCREEN :: NS.UInteger(1 << 14)
BEHAVIOR_PRIMARY :: NS.UInteger(1 << 7)
BEHAVIOR_AUXILIARY :: NS.UInteger(1 << 8)
BEHAVIOR_NONE :: NS.UInteger(1 << 9)

// The first four take a notification, the last two the window itself.
FULL_SCREEN_SELECTORS := [Full_Screen_Event]cstring {
	.Will_Enter   = "windowWillEnterFullScreen:",
	.Did_Enter    = "windowDidEnterFullScreen:",
	.Will_Leave   = "windowWillExitFullScreen:",
	.Did_Leave    = "windowDidExitFullScreen:",
	.Enter_Failed = "windowDidFailToEnterFullScreen:",
	.Leave_Failed = "windowDidFailToExitFullScreen:",
}

ak_full_screen :: proc(b: ^Backend, w: ^Window) -> Full_Screen_Facts {
	// lifetime: the session owns the native window until detach and release.
	win := w.native_state.window
	if win == nil {
		return {}
	}
	style := intrinsics.objc_send(NS.UInteger, win, "styleMask")
	behavior := intrinsics.objc_send(NS.UInteger, win, "collectionBehavior")
	return {
		full = style & STYLE_FULL_SCREEN != 0,
		can = style & STYLE_RESIZABLE != 0 && behavior & (BEHAVIOR_NONE | BEHAVIOR_AUXILIARY) == 0 &&
		intrinsics.objc_send(bool, win, "isVisible") && !intrinsics.objc_send(bool, win, "isMiniaturized"),
	}
}

// AppKit documents toggleFullScreen: only for a window with the Primary behavior. It is added
// at the first request, so a window that never asks keeps its behavior.
ak_toggle_full_screen :: proc(b: ^Backend, w: ^Window) {
	// lifetime: the session owns the native window until detach and release.
	win := w.native_state.window
	if win == nil {
		return
	}
	NS.scoped_autoreleasepool()
	behavior := intrinsics.objc_send(NS.UInteger, win, "collectionBehavior")
	if behavior & (BEHAVIOR_PRIMARY | BEHAVIOR_AUXILIARY | BEHAVIOR_NONE) == 0 {
		intrinsics.objc_send(nil, win, "setCollectionBehavior:", behavior | BEHAVIOR_PRIMARY)
		// A synchronous delegate call can stop the session or settle this request.
		if w.stopped || !w.full.sent do return
	}
	intrinsics.objc_send(nil, win, "toggleFullScreen:", (^NS.Object)(nil))
}

imp_full_screen :: proc "c" (self: ^NS.Object, cmd: NS.SEL, sender: ^NS.Object) {
	context = runtime.default_context()
	// lifetime: the session owns its delegate and clears its slot before release.
	w := delegate_window(self)
	if w == nil || sender == nil {
		return
	}
	NS.scoped_autoreleasepool()
	for name, e in FULL_SCREEN_SELECTORS {
		if ObjC.sel_registerName(name) != cmd {
			continue
		}
		mine := rawptr(sender) == rawptr(w.native_state.window) if e >= .Enter_Failed else note_is_window(w, (^NS.Notification)(sender))
		if mine {
			window_full_screen_event(w, e)
		}
		return
	}
}
```

## 6. Ownership and failure

No allocation, retain, thread, block or timer is added. The state lies in `Window`, which the session owns.

| Case | Result |
|---|---|
| A delegate call after detach, for another window, or with a nil sender | Ignored (`delegate_window`, sender check) |
| AppKit calls the delegate inside `toggleFullScreen:` and the hook calls `request_close` | The stop gate clears the request. The code after the call reads only `w`, which outlives the timer callback, and tells nothing |
| `toggleFullScreen:` does nothing | `failed` after 30 ticks |
| The change starts after those 30 ticks | Told as an ordinary change |
| A delegate call in an impossible order | The state follows it; an open request that it contradicts fails |
| A did or failure call never comes after a will call | The state stays `Entering` or `Leaving` and requests answer `Busy`. Gekko does not guess. Closing works |

## 7. Model

`tests/full_screen/full_screen.qnt` is written with this design. AppKit is free in it: every delegate call may
come in every state, and the native facts of each tick are arbitrary. Stop is possible in every state.

`safe` states: no request is lost; no forbidden native or hook call; an open request belongs to a Live window
in the opposite settled state; after the stop nothing is called, told or accepted; nothing stays untold once a
delegate call or a tick finds no hook on the stack.

Measured: typecheck passed, the six directed runs passed, and Veil proved `safe` over all 1,399 reachable states
(110 s). The four witnesses `noToggle`, `noExpiry`, `noKeptFailure` and `noStopInMotion` are violated as
required. Three broken copies (contradiction not reported, stop keeps the request, native bit not read) each
violate `safe`.

In implementation, Raven verified `safe` across the same 1,399 reachable
states and found all four witnesses. The Odin replay passed all 1,000 random
and six directed traces with zero leaks and bad frees.

Limits: one window; depth 0 or 1; `LIMIT` is 3 ticks instead of 30; a request made inside the full-screen hook
itself is left to a unit test. There is no arithmetic, so there is no Lean part.

## 8. Tests

Expectations come from the rules above, written as literals, never from the code under test.

`window/full_screen_test.odin`, fake backend:

| Test | Must show |
|---|---|
| `full_screen_answers` | All 4 states x 3 requests, state set through events. `No`: Accepted, Already, Accepted. `Yes`: Already, Accepted, Accepted. `Entering` and `Leaving`: three times Busy. After one Accepted: Busy for all three. The ledger has no toggle yet |
| `full_screen_unavailable` | nil, before Live (inside init), after stop, after cleanup, `can = false`, unattended, nonactivating, utility panel, backend without the entries. No toggle in any case |
| `full_screen_journey` | enter and leave by request, then by events alone; the hook hears Entering, Yes, Leaving, No, none of them failed; one toggle for each request |
| `full_screen_failures` | both failure calls after a will call and directly after the toggle; `can` lost between request and tick; native bit already in the requested state; will-leave during an enter request. Each: one call with `failed`, no open request, the next request is Accepted |
| `full_screen_silent` | 29 waiting ticks tell nothing, tick 30 tells `{No, failed}`; a later will-enter is told as `{Entering, false}` |
| `full_screen_nested` | request in key, draw and full-screen hook: toggle only on a later tick; will and failure inside a key hook: one later call `{No, failed}`; a tick inside a draw, in `text_dispatch` and while a pane's hook runs does nothing |
| `full_screen_stop` | stop in each of the 4 states, and with an unsent and a sent request: no later toggle or hook call, last state readable in the close hook, `No` after cleanup. Also `toggle_script` sends will-enter and the hook calls `request_close` |
| `full_screen_side_and_content` | pane reads and asks for its host; `side_open` with the hook is `Bad_Config`, pane `replace_content` is `Bad_Hooks`; real `replace_content` with an open request: new content hears only the end |
| `full_screen_config` | hook without either backend entry is `Bad_Config`; an unattended window accepts the hook |
| `full_screen_unused` | 100 health ticks without a request: no fact sample, no toggle |

`window/full_screen_darwin_test.odin`. Nothing is shown. The stand-in is an `NSObject` subclass that answers
`styleMask`, `collectionBehavior`, `setCollectionBehavior:`, `isVisible`, `isMiniaturized` and
`toggleFullScreen:`, and counts calls. Store it as `native_state.window`, as
`resident_notifications_must_name_the_owned_window` does.

| Test | Must show |
|---|---|
| `full_screen_delegate_calls` | each of the six selectors is sent to a real `GekkoWindowDelegate` with `objc_send`; the state becomes 1, 2, 3, 0 and the failures return to 0 and 2. Failure calls carry the window, not a notification. Another window, nil, unbound storage and a cleared slot change nothing |
| `full_screen_native_facts` | all 32 combinations of resizable, None, Auxiliary, visible and minimised, with a literal rule: `can` only for resizable, visible and nothing else. Bit 14 alone decides `full` |
| `full_screen_native_toggle` | behavior 0 becomes 128 and the selector comes once with a nil sender; 128, 256 and 512 stay unchanged |
| `full_screen_unordered_window` | a real window that is never ordered: `can` and `full` are false, a request is `Unavailable`, its behavior stays 0, it stays invisible |

`tests/full_screen/replay/main.odin` replays ITF traces through the same procedures on the fake backend, built
with `-define:FULL_SCREEN_TICKS=3`.

**Controls** (`ODIN_CHECK_CONTROLS=1`). Each text occurs exactly once in `window/full_screen.odin`, or in the file
named. The unchanged copy passes the same test first.

| Control | Change | Must fail |
|---|---|---|
| `lost-request` | `s.failed = s.failed \|\| failure \|\| !reached` → the same line without `\|\| !reached`, followed by a line `_ = reached` | `full_screen_failures` |
| `no-deadline` | `if s.ticks >= FULL_SCREEN_TICKS {` → `if s.ticks < 0 {` | `full_screen_silent` |
| `wrong-way` | `if facts.full == (s.ask == .Leave) && (facts.full \|\| facts.can) {` → `if facts.full \|\| facts.can {` | `full_screen_failures` |
| `two-requests` | `if s.ask != .None \|\| s.now == .Entering \|\| s.now == .Leaving {` → `if s.ask != .None {` | `full_screen_answers` |
| `late-stop` | `window/session.odin`: `	window_full_screen_end(w)\n` removed | `full_screen_stop` |
| `failure-sender` | `window/full_screen_darwin.odin`: `if e >= .Enter_Failed else` → `if e > .Leave_Failed else` | `full_screen_delegate_calls` |

`late-stop` needs the test to read `w.full.ask` after the stop, because `deliverable` also blocks the calls.
`failure-sender` treats a window as a notification. The stand-in must therefore answer `object` with nil, so that
the mutant fails the assertion and does not crash.

**By hand, in a real window.** Not covered by any test here:

- Control-Command-F and Escape in Bukko; the green button; the View item; the hook order during the real animation.
- A second key press during the animation, and closing during the animation and in full screen.
- Entering while macOS is switching spaces, which is where the failure calls come from.
- A window with a side view and a transparent window in full screen; two displays.
- That AppKit enters for a window whose Primary behavior was set at the first request.

## 9. Task `verify:full-screen`

```toml
[tasks."verify:full-screen"]
description = "Verify full screen requests and changes: fake-backend and delegate tests without a shown window, replay of the directed model runs and fault controls"
depends = ["build:raven"]
run = "python -B tests/full_screen/check.py"
```

`tests/full_screen/check.py` follows `tests/command_keys/check.py` (`Check`, `stage_mutant`, evidence and
manifest) and runs these jobs through `check_runner.parallel`, width 3:

1. **tests**, for each mode of `check_modes.modes()`: build `window` once as a test binary with the flags of
   `command_keys/check.py`, then run exactly the 14 tests above with `gate_verdicts.selection_argv` and
   `tests_ran`. Namespace `window`. Atomic-access vet runs against the production
   package separately because pre-existing window tests directly seed and read
   atomic fields in fixtures.
2. **replay**: build the replay with `-vet -o:none -define:FULL_SCREEN_TICKS=3`; `quint test` with
   `--backend rust --out-itf` writes the directed traces; require exactly the six names; replay them and require
   `Replayed 6 traces` with `leaks=0 bad_frees=0`. Then change `toggled` in one step of a copied trace and
   require exit 1 naming that step and field (an ordinary test, not a control).
3. **model plan**: `formal_part.replayed` for the model and replay with `samples=1000, steps=60, traces=1000`,
   seed 12345, `flags=("-define:FULL_SCREEN_TICKS=3",)`. The proofs themselves run in `verify:formal`.
4. **source rule**: `window/full_screen.odin` has no import, and `toggleFullScreen:` occurs in production code
   only in `window/full_screen_darwin.odin`.

Afterwards `fault_controls.gate("verify:full-screen", ...)` with the six controls.

## 10. Implementation steps

1. Keep `tests/full_screen/full_screen.qnt`. Change it only together with this document.
2. Add the two files of section 5 as printed.
3. `window/types.odin`: in `Hooks` after `reduce_motion`:
   `full_screen: proc(w: ^Window, user: rawptr, change: Full_Screen_Change),` with a comment from rule 6.
   At the end of `Backend`: `full_screen: proc(b: ^Backend, w: ^Window) -> Full_Screen_Facts,` and
   `toggle_full_screen: proc(b: ^Backend, w: ^Window),`. At the end of `Window`: `full: Full_Screen_State,`.
4. `window/backend.odin`: add `full_screen = ak_full_screen,` and
   `toggle_full_screen = ak_toggle_full_screen,` to the ordinary, resident and retained backends. Leave the
   unattended and side backends alone.
5. `window/session.odin`: call `full_screen_backend_ok(b, config, hooks)` in `window_begin` beside
   `motion_backend_ok`; `window_full_screen_end(w)` in `window_stop` directly after `window_frame_clock_end(w)`;
   `window_full_screen_step(w)` in `window_health_tick` directly after `window_replace_step(w)`.
6. `window/classes.odin`, in `window_delegate_class` before `FRAME_TICK_SEL`: for each name in
   `FULL_SCREEN_SELECTORS`, `ok = add(c, name, auto_cast imp_full_screen) && ok`.
7. `window/replace.odin`: the backend check beside `motion_backend_ok`; `r.hooks.full_screen != nil` beside
   `close_request` in the pane condition; `window_full_screen_content(w)` after `w.vis = {}`.
   `window/side.odin:111`: `h.full_screen != nil` beside `close_request`.
8. `window/fake.odin`: `Fake_Op.Toggle_Full_Screen` at the end; fields `full_screen_facts: Full_Screen_Facts`
   (`fake_init` sets `can = true`), `full_screen_samples: int` and `toggle_script: proc(w: ^Window, f: ^Fake)`.
   The facts entry counts and returns; the toggle entry notes the ledger and runs the script.
9. Run the type check. Write the tests of section 8 and run them.
10. Write the replay after `tests/close_request/replay/main.odin`. `request`: `request_full_screen`. `event`:
    `window_full_screen_event`. Restore entry eligibility before each `request`,
    since only `tick` varies those facts in the model. `tick`: set the facts,
    then `window_health_tick`. `push` and `pop`:
    `dispatch_begin` and `dispatch_end`. `replace`: `window_full_screen_content`. `stop`: `request_close`. `open`: clean up, then a new session. Compare the eight
    fields of `state` (`live` is Live and not stopped), `answer`, `toggled` (difference of the ledger count) and
    `heard`. Reject unknown operations and arguments.
11. `raven.json`: model `"tests/full_screen/full_screen.qnt": {"verify": ["safe"], "refute": ["noToggle",
    "noExpiry", "noKeptFailure", "noStopInMotion"], "traces": 1000}`; replay `"tests/full_screen/replay":
    {"inputs": [], "models": ["tests/full_screen/full_screen.qnt"], "flags": ["-define:FULL_SCREEN_TICKS=3"]}`.
12. `mise.toml`: the task of section 9, and `"verify:full-screen"` at the end of `[tasks.test] depends`.
    `check-runner.toml`: `[tasks."verify:full-screen"]` with `reads = ["."]` (control copies link every top
    directory). `tests/check_modes/check.py`: `"tests/full_screen/check.py"` in `GATES`.
    `tests/imports/check_hidden.py`: the two public procedures in `USED`, `window.full_screen_settle` in
    `HIDDEN`.
13. `formal_part` refuses untracked files. Run `git add -N tests/full_screen` (an index entry, no commit) before
    `verify:full-screen`, and say so in the report.
14. `README.md`, after "Visibility": a short section with rules 2, 3, 7 and 8 and the Escape example.
    `window/design.md`: one paragraph that points here.
15. Run `bin/raven verify tests/full_screen`, `mise run verify:full-screen`, the same with
    `ODIN_CHECK_CONTROLS=1`, and the gate tasks `verify:check-modes`, `verify:packages`, `verify:safety`,
    `verify:unattended-window`, `verify:window-retirement`. Also `verify:gekko-side`, `verify:motion` and
    `verify:close-request`, whose controls anchor in files changed here. Left for stage 4: `mise run check`.

## 11. Decision: change of client inside a key callback

The second gap asks Gekko for a "deferred take": a text field should get the keyboard although another client
still delivers the key that asked for it. **It does not belong in Gekko. It belongs in one helper in Emaki.**

- Gekko already has the parts. A session that delivers is pinned and `ime.detach` answers `Busy`
  (`ime/appkit.odin:185`). `Route.settled` is called after the outermost message, without a pin, and may detach
  or destroy the session (`ime/route.odin:111-132`).
- `text_field` defers a change only for its own field, because only there it owns both sides
  (`text_field/slot.odin:177`). For a foreign session it answers `View_In_Use` (`slot.odin:91`).
  To take the view it would have to decide whether that client's composition is committed or cancelled, whom to
  tell, and who gets the view back after a failure. Only the host that owns both clients knows this.
- A queue in `ime` would keep a pointer to a waiting client across callbacks that may destroy it. The host would
  have to cancel it in each of its exits, which is the flag it has today.
- What is repeated is host code: note the wish while the route runs, act in `settled`, drop it on release and
  Escape (Bukko `odin/epub_reader/bar.odin:133`, `route.odin:50`, `host.odin:278`). Bukko builds on Emaki, so
  a helper there serves both products, above `text_field` and `ime`.

Look at it again if a host without its own `ime.Route` needs the same, or if one native message must move the
keyboard between two clients without a point where the first is settled.

## 12. Gekko gaps and duplicates

- `native_menu.Row` still has a key without modifiers, so a View item cannot show Control-Command-F. Needed:
  `modifiers`. Not part of this slice.
- Duplicated between Emaki and Bukko, from Bukko's list: `command_text`, and the wrapping of an editor's
  `ime.Route` to put Vim in front.

## 13. Left open

- No queue of requests, no custom animation, presentation options, tiling or full-screen size limits.
- No start of a window in full screen; a host can ask in its first hook after init.
- A stuck `Entering` or `Leaving` (section 6) is reported as `Busy` and not repaired.
- Adoption in Bukko and Emaki.
