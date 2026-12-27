# Motion: reduce-motion setting, frame clock, visibility sample

Status: implemented for slice `gekko-motion`, base `13454f9`; checked with `mise run verify:motion`. Emaki and Bukko
have not adopted it. A real settings change and most real display changes were not exercised, see [Left open](#left-open).
"Must" marks a requirement. Consumers read for this, unchanged by this slice: Emaki `57cf6e08`, Bukko `9be4ff8`.

A working prototype is in the shared notes directory of this run, under `gekko-motion/prototype`: new files plus
`edits.patch` for existing ones (`git apply --check` passes on the base). It compiles with `-vet` and was run natively.
[Design evidence](#design-evidence) says what was measured. If the notes are gone, this document is enough.

| Part | Owner | New package? |
| --- | --- | --- |
| Reduce-motion setting and change hook | `window/reduce_motion.odin`, `window/reduce_motion_darwin.odin` | no |
| Frame clock | `window/frame_clock.odin`, `window/frame_clock_darwin.odin` | no |
| Public visibility sample | `window/visibility.odin` | no |
| Easing and progress helpers | not added, see [Decisions](#decisions) | - |
| `verify:window-capture` repair | `tests/window_capture/check.py`, `mise.toml` | - |

## Current gap

| Fact | Evidence |
| --- | --- |
| Gekko reads reduce-**transparency** only, for its own backdrop. Nothing reads reduce-motion. | `window/backdrop_darwin.odin:22`; no `ReduceMotion` in the repository |
| Gekko has no display link. The only periodic source is the 0.1 s health timer. | `window/appkit.odin:46`, `window/backend.odin:735`; no `displayLink` in the repository |
| `Hooks.visibility` reports changes, but there is no public way to ask for the current value. | `window/types.odin:183`, `window/visibility.odin:28` |
| The sampler Bukko calls is exported, but internal by name. | `window/backdrop_darwin.odin:42` |
| Bukko's canvas glide and pulses run on a 0.02 s `NSTimer`. It calls `win.bd_sample_visible` on every tick. | Bukko `odin/canvas_window/host.odin:28`, `:350`, `:508` |
| Bukko's canvas follows only `--reduce-motion`, not the system. | Bukko `odin/canvas_window/host.odin:42`, `:700` |
| Bukko's reader reads `isMiniaturized` and `occlusionState` itself and registers three observers. | Bukko `odin/reader_window/host.odin:437`, `:438`, `:675` |
| `verify:window-capture` always fails at `quint-verify`. | [Capture gate](#capture-gate) |

The brief matches the code. One detail to add: the vet warning that consumers trip over appears only when a **test
binary** is built. `odin check window -vet` never shows it, so a check built on that command would pass while broken.

## User journey

1. A reader jumps to a card. The view glides there in step with the display they are looking at.
2. They drag the window to another screen. The glide continues at that screen's rate.
3. They cover, minimise or hide the window. Animation work stops. When the window returns, the glide continues from
   where it was; it does not jump.
4. They turn on *Reduce motion* in System Settings. Open windows learn about it without a restart and stop gliding.
5. They close the window in the middle of a glide. Nothing calls into the closed window.

## Decisions

- **`NSWindow displayLinkWithTarget:selector:` (macOS 14).** AppKit keeps this link on the display the window is on,
  and it fires on the main run loop, so there is no thread to synchronise. `CVDisplayLink` calls back on its own thread
  and would have to be retargeted by hand.
- **No fallback timer.** Without that method `frame_clock_start` returns false and the host shows the end state.
- **The source exists only while it is needed.** It is created when the clock runs in a Visible window, and invalidated
  otherwise. A stopped, paused or hidden clock therefore causes no wakeups of its own.
- **The hook answers whether it wants another frame.** A hook that forgets to answer stops the clock, so the mistake
  is visible and costs no battery.
- **Clock time is animation time.** Paused and hidden periods add nothing, and one tick adds at most 100 ms. A stalled
  main thread then slows an animation down instead of skipping to its end. Frames are never queued: a stall produces one
  tick that reports how many were missed.
- **The window delegate is the target of the link and of the notification.** It already rejects stale senders through
  its session slot (`delegate_window`), so no new class and no new lifetime are needed.
- **`reduced_motion` returns what the window last told, not a fresh sample.** Otherwise a host could read a new value,
  see it change back before the hook ran, and never hear about it.
- **Unknown means reduced**, as for reduce-transparency. Unattended windows also report reduced: their results must not
  depend on the user's settings.
- **No easing package.** The bar was two real copies. The nearest pair is one curve, `1 - (1 - t)^3`: Emaki
  `odin/strip_layout/layout.odin:199` (`f64`, 0 to 1) and Bukko `odin/canvas_window/motion/motion.odin:34` (exact `i64`
  interpolation, with its own proof in `Pan.lean`). Neither can replace the other without changing results. Emaki's
  `ease_cubic` (`odin/space_editor/input.odin:678`), its strip glide decay and Bukko's sine pulse each exist once.
- **No Lean and no Quint.** See [What proofs must establish](#what-proofs-must-establish).

## Package boundaries

- All code is in `window`, which gains no dependency. `frame_clock.odin` and `reduce_motion.odin` import **nothing**.
  Apple imports stay in the `_darwin` files.
- `window` does not learn about animations. It has no easing, duration or target value.
- The example `tests/motion/consumer` may import `window` and `metal` only.

## Public API

### `window/frame_clock.odin`

```odin
MAX_STEP_US :: i64(100_000) // the most animation time one tick can add
MAX_MISSED  :: 120

Clock_Phase :: enum u8 { Stopped, Paused, Running }

Frame_Tick :: struct {
	time_us:     i64, // animation time since the clock was started from Stopped
	delta_us:    i64, // 0 on the first tick after a start, pause or hidden window; at most MAX_STEP_US
	interval_us: i64, // refresh interval of the display the window is on
	missed:      int, // display frames skipped since the previous tick, at most MAX_MISSED
}

frame_clock_start :: proc(w: ^Window) -> bool
frame_clock_pause :: proc(w: ^Window)
frame_clock_stop  :: proc(w: ^Window)
frame_clock_phase :: proc(w: ^Window) -> Clock_Phase

window_frame_clock_sync :: proc(w: ^Window) -> bool                          // called by the backend
window_frame_tick       :: proc(w: ^Window, now_us, interval_us: i64) -> bool // called by the backend
```

### `window/reduce_motion.odin`

```odin
reduced_motion     :: proc(w: ^Window) -> bool // valid from the init hook through close
window_motion_poll :: proc(w: ^Window)         // called by the backend
```

### `window/visibility.odin`

```odin
current_visibility :: proc(w: ^Window) -> Visibility // valid from the init hook through close
```

This is the one supported sample. It is `.Hidden` for a nil, closed or unattended window. It is not debounced, so
`.Covered` can appear briefly while a window is being ordered in, where the hook would wait for two health ticks.

`bd_sample_visible` keeps its name, body and visibility. Only its comment changes: "Kept for Bukko's canvas_window until
it moves to current_visibility."

### `window/types.odin`

Append to `Hooks`, in this order, after `visibility`:

```odin
	// Optional. One call per display frame after frame_clock_start, only while the window is
	// Visible, never after stop, pause or close. True asks for the next frame, false stops.
	frame_tick: proc(w: ^Window, user: rawptr, tick: Frame_Tick) -> bool,
	// Optional. The system's reduce-motion setting changed. Read it with reduced_motion.
	reduce_motion: proc(w: ^Window, user: rawptr, reduced: bool),
```

Append to `Backend`, after `visibility`:

```odin
	// Makes (true) or removes (false) the native frame source. Required with visibility when
	// Hooks.frame_tick is set. False: no source could be made.
	frame_clock:   proc(b: ^Backend, w: ^Window, on: bool) -> bool,
	reduce_motion: proc(b: ^Backend, w: ^Window) -> bool, // required when Hooks.reduce_motion is set
```

`Window` gains `clock: Clock_State` and `motion: Motion_State`. `Native_State` gains `clock_link: ^NS.Object`.

### Scripted sources for tests (`window/fake.odin`)

A consumer's windowless test sets `Config.backend = &fake.b` and scripts both sources:

```odin
	reduced_motion: bool, // scripted system setting; then call window_motion_poll
	fail_clock:     bool, // no source can be made
	clock_id:       int,  // the live frame source, zero for none
	clock_ids:      int,  // sources made so far

fake_frame :: proc(w: ^Window, f: ^Fake, id: int, now_us, interval_us: i64) -> bool
```

`fake_frame` delivers a frame at a scripted time only if `id` is the live source, which is the same identity check the
AppKit callback makes. `Fake_Op` gains `Clock_On` and `Clock_Off` **at the end**.

### Consumer contract

- Everything is main thread only. The hooks run on the main thread, at dispatch depth one, in the saved context.
- `frame_clock_start` returns false, with the clock Stopped, when there is no `frame_tick` hook, before Live (so also
  inside `init`), after stop, in unattended mode, and when no source can be made. **Show the end state at once then.**
- Starting while hidden is accepted. Ticks begin when the window can be seen.
- Start from Paused continues; start while Running changes nothing.
- `request_display` inside a tick paints that frame. A tick does not paint by itself.
- Inside a tick, the host may call start, pause, stop and `request_close`. Its return value counts only if it called none
  of them. In particular, a new animation started during the last tick of an old one keeps the clock running.
- Measure from the first tick that sees the animation, not from `frame_clock_start`.

```odin
on_tick :: proc(w: ^window.Window, user: rawptr, t: window.Frame_Tick) -> bool {
	a := (^App)(user)
	step(&a.glide, t.time_us)
	window.request_display(w)
	return a.glide.active
}
glide_to :: proc(a: ^App, target: Point) {
	begin(&a.glide, target)
	if window.reduced_motion(a.w) || !window.frame_clock_start(a.w) {
		finish(&a.glide)
		window.request_display(a.w)
	}
}
```

## Invariants

1. A tick is delivered only if the clock is Running, the window is Live and not stopped, a sample taken **for this frame**
   says Visible, no other hook is on the stack, and the frame comes from the live source.
2. A native source exists only while the clock is Running and the window is Live. At most one exists per window.
3. After `frame_clock_stop`, `frame_clock_pause`, `request_close`, a native close or a failure returns, no tick arrives,
   also when the call was made inside a tick.
4. `time_us` never decreases between a start from Stopped and the next stop. `0 <= delta_us <= MAX_STEP_US` and
   `0 <= missed <= MAX_MISSED`.
5. The first tick of every source has `delta_us == 0` and `missed == 0`.
6. A burst never happens: any number of missed frames yields one tick.
7. The `reduce_motion` hook is called only on a change, and inside it `reduced_motion(w)` equals its argument.
8. Without the new hooks, no display link is made. The only new work is one settings sample per health tick.

## State rules

`Clock_State` is `{phase, on, stamped, again, last_us, time_us}`; `on` means the native source exists.

- **`clock_off`**: clear `stamped`; if `on`, clear it and call `b.frame_clock(false)`. Clear `stamped` **only here**: a second
  reset elsewhere hides the `gap-counted` control.
- **Sync**: if not Running, or not deliverable, or the sample is not Visible: `clock_off`, return true. Test in that order,
  so an idle clock takes no sample. Otherwise, if not `on`, set `on = b.frame_clock(true)`. Return `on`.
- **End**: `clock_off`, phase Stopped, `time_us = 0`.
- **Start**: refuse as listed above. Set Running and `again`, sync, and on false end and return false.
- **Pause**: only from Running. **Stop**: end, unless already Stopped.
- **Tick**: return false if not `on`. Sync. Return false if not `on` any more, or `depth != 0`, or the startup guard is held.
  Clamp the interval to 1..`MAX_STEP_US`. If `stamped` and time advanced by `raw`:
  `delta = min(raw, MAX_STEP_US)`, `missed = clamp((raw + interval/2)/interval - 1, 0, MAX_MISSED)`.
  `last_us` never moves back within one source. Then `dispatch_begin`, clear `again`, call the hook in `w.ctx`, and
  if it answered false, `again` is clear and the phase is still Running, end the clock. Then `dispatch_end`.
- **Setting**: `Motion_State` is `{known, reduced}`. Seed it in `window_init_hook` before the host's `init`, unless the
  entry is nil or the window is unattended. Poll only when known, at depth 0, outside the startup guard and deliverable.
  On a change store it, then call the hook if set.

A hook without its backend entry is `Bad_Config`, as for `visibility`. Unattended windows ignore both hooks.

## Ownership and failure paths

| Case | What happens |
| --- | --- |
| Link | `+1` in `ns.clock_link` from creation to `ak_frame_clock(false)`, which clears the field, invalidates, then releases. The link retains the window delegate until it is invalidated. |
| Stop gate | `window_stop` ends the clock **before** `b.quiesce`, for every reason: requested, native close, failure. |
| Late sender | `delegate_window` returns nil after detach, and the callback compares the sender with `ns.clock_link`. |
| Close inside a tick | The stop gate removes the source. `dispatch_end` balances the depth. Cleanup waits for `callback_active` as today. |
| Modal loop inside a hook | Frames arriving there are dropped. The next tick reports them as missed and adds at most 100 ms. |
| Covered or hidden without a notification | The next frame samples first and removes the source without calling the host. |
| Window visible again | Occlusion and geometry notifications resume it; the health tick is the backstop. |
| Source creation fails later, after a hidden start | The clock stays Running without ticks and retries on each health tick. |
| Non-finite or absurd link timestamps | The frame is dropped. |
| Observer | Added once during `.Delegates`, for attended windows, and removed in `ak_detach`, which also runs when `.Delegates` fails. |
| Notification missed, or sent inside another hook | The health tick samples the setting as well. |

**The run-loop mode must be `NS.RunLoopCommonModes`, the exported constant.** An equal string made with `NS.AT` is accepted
without an error, and the link then never fires. This was found by running the prototype; a control guards it. Common modes
keep ticks coming during live resize and sheets.

## Capture gate

**Cause.** `tests/window_capture/check.py:103` runs `.raven/raven quint verify` with `cwd=evidence.resolve()`, which is
Raven's own output directory. Raven prepares output links for the directory it runs in, so it treats that directory as a
project. It finds the real `_apalache-out` directory there, expects a link into
`<output>-<hash>/_apalache-out`, and refuses. Nothing is wrong with the model or with Raven.

**Repair.** Run it from the checkout root, as every other task does. Remove the `cwd` argument from both calls (`:105`,
`:112`) and the now unused `cwd` parameter of `run`. No vendor change, no migration, nothing to delete.

**Unattended: yes.** The probe uses a nonactivating window and fails if the application becomes active or key, or if the
frontmost application changes. So a person switching applications during its few seconds makes it fail. That is a correct
refusal, not something to retry.

**Ordering.** Gekko windows open at the same origin, and this one (321 x 240) covers the example of `verify:draw-helpers`
(320 x 200), which fails when it hears `.Covered`. Tasks in `[tasks.test]` run in parallel, so use mise's `wait_for`.

## What proofs must establish

Nothing. The clock has three phases and three flags, and the arithmetic is one clamp and one rounded division. The Odin test
runs **every** sequence of four events after a start, 50,625 of them, through the production code against an oracle that
only looks back over the event history. A Quint model would repeat the same small state space, and its random
replay would cover less of the production code. Say so in the implementation notes instead of adding an empty proof.

## Files

| File | Change |
| --- | --- |
| `window/frame_clock.odin`, `window/reduce_motion.odin` | New: decisions and public API, no imports |
| `window/frame_clock_darwin.odin`, `window/reduce_motion_darwin.odin` | New: display link, setting, observer |
| `window/types.odin`, `window/appkit.odin` | Hooks, backend entries, state fields |
| `window/session.odin` | Two config checks, seed before `init`, end in `window_stop` |
| `window/backend.odin` | Entries in the AppKit, resident and retained backends; observer; health tick |
| `window/classes.odin` | Two delegate methods; sync after both visibility polls |
| `window/visibility.odin`, `window/visibility_darwin.odin` | `current_visibility`; no native window is `.Hidden` |
| `window/backdrop_darwin.odin` | Comment on `bd_sample_visible` |
| `window/fake.odin` | Scripted sources |
| `window/frame_clock_test.odin`, `window/motion_test.odin` | New tests |
| `tests/motion/consumer/{main,driver}.odin`, `tests/motion/check.py` | New example, native scenarios, gate |
| `tests/window_capture/check.py`, `mise.toml`, `README.md`, `window/design.md` | Repair, tasks, documentation |

## Tests

### `window/frame_clock_test.odin`

1. `clock_sequences`: a start, then all 15^4 sequences of Start, Pause, Stop, Show, Hide (no notification), Cover, Health,
   Frame, Frame answering false, false after a start, stop / pause / close inside the frame, a frame of an old source,
   and Close. The oracle uses the history only: a frame is heard iff the last phase-changing event was a start, the last
   visibility event was Show, and no close happened. Its time is the sum of capped gaps between heard frames with no
   interruption in between. Check delivery, time, depth, and that `Clock_On - Clock_Off` is 1 exactly when a source
   is live. After every sequence, close and check that no source is left and that a late frame does nothing.
   Require 50,625 sequences and more than 10,000 heard ticks.
2. `clock_step_table`, computed by hand from invariants 4 to 6. Each row is the display time, then interval, delta, missed:

   | now | interval | delta | missed | why |
   | --- | --- | --- | --- | --- |
   | 1,000 | 16,667 | 0 | 0 | first tick |
   | 17,667 | 16,667 | 16,667 | 0 | one frame at 60 Hz |
   | 51,001 | 16,667 | 33,334 | 1 | one frame lost |
   | 51,001 | 16,667 | 0 | 0 | same frame again |
   | 40,000 | 16,667 | 0 | 0 | time goes back |
   | 67,668 | 16,667 | 16,667 | 0 | measured from 51,001 |
   | 76,001 | 8,333 | 8,333 | 0 | moved to a 120 Hz display |
   | 576,001 | 8,333 | 100,000 | 59 | 500 ms stall: 60 intervals |
   | 10,576,001 | 8,333 | 100,000 | 120 | both limits |
   | 10,576,002 | 0 | 1 | 0 | bad interval |

3. `clock_refusals`: start returns false and leaves Stopped for nil, no hook, inside `init`, after stop, unattended, and
   `fail_clock`. A start while Hidden returns true and makes no source. `frame_tick` without `frame_clock` or without
   `visibility` is `Bad_Config`; unattended ignores both. An idle clock takes no visibility sample.
4. `clock_nested`: a frame delivered while a key hook is on the stack is dropped, and the next one is not.
5. `clock_reopen`: a second session on the same storage starts Stopped at time 0, and a source id of the first is ignored.

### `window/motion_test.odin`

1. `motion_setting`, for both initial values: `init` reads the seeded value; no change says nothing; a change is not visible
   through `reduced_motion` until told; a poll inside a key hook or inside the hook itself does nothing; one change gives one
   call; `request_close` inside the hook unwinds, and nothing follows. A nil window and a window before `init` read true.
2. `motion_config`: hook without entry is `Bad_Config`; no hook still updates `reduced_motion`; unattended reads true; a
   change made during `init` is told after Live.
3. `visibility_current`: each fake value is returned; nil, before begin, after cleanup and unattended read `.Hidden`.

### Example and native scenarios (`tests/motion/consumer`)

`main.odin` uses public API only: a square glides to where the user clicks, using the pattern above. `driver.odin` holds the
scripts. The window is nonactivating, and `init` moves it to (400, 400) so that other test windows do not cover it.
Every scenario fails if the application is active, if a tick arrives off the main thread, after close, or while
`current_visibility` is not Visible, and if the run ends with a GPU failure.

| Scenario | Script | Independent expectation |
| --- | --- | --- |
| `frames` | Run 1 s; stop inside a tick; wait; start; pause; wait; start; block the main thread 500 ms; `request_close` inside a tick | At least 10 ticks. `time_us` is at most the monotonic wall time + 50 ms and at least half of it. No tick after stop or during pause, time continues after pause, one tick with `missed > 0` after the block and `delta_us == MAX_STEP_US`, no tick after close |
| `hidden` | Order out, order front, miniaturize, deminiaturize, each after a wait for the animation | Ticks stop within one turn and resume; time does not grow while hidden |
| `idle` | Retain the live link, stop, compare its `timestamp` 0.1 s and 0.4 s later | It advanced while running and does not advance after stop: the source is dead, not just ignored |
| `move` | Move the window to the other screen and back | Ticks continue and time never decreases. With one screen print `SKIP move: one display`, and record it as **not exercised** |
| `setting` | Read the real value; script the opposite; post the workspace notification; check in the same turn | The hook heard it once, before any health tick. Then script the old value without a notification: heard again within 0.3 s |

`setting` needs `-define:MOTION_NATIVE_TEST_HOOKS=true`, which only adds a scripted value in front of the real read. The
notification is posted to this process's own center. The system setting is never written.

### Mutation controls

Each runs on a private copy whose unchanged version passes first. The mutant must build, and the named test must fail.

| Control | Change | Must fail |
| --- | --- | --- |
| `end-ignored` | `if !more && !c.again && c.phase == .Running {` to `if false {` | `clock_sequences` |
| `restart-lost` | drop `!c.again &&` | `clock_sequences` |
| `hidden-tick` | drop the sync at the start of `window_frame_tick` | `clock_sequences` |
| `after-stop` | drop `window_frame_clock_end` from `window_stop` | `clock_sequences` |
| `gap-counted` | drop `c.stamped = false` from `clock_off` | `clock_sequences` |
| `uncapped` | `min(raw, MAX_STEP_US)` to `raw` | `clock_step_table` |
| `time-back` | `last_us = now_us` always | `clock_step_table` |
| `told-again` | `if now == w.motion.reduced {` to `if false {` | `motion_setting` |
| `nested` | drop `w.depth != 0` from the setting poll | `motion_setting` |
| `mode-literal` | `NS.RunLoopCommonModes` to `NS.AT("kCFRunLoopCommonModes")` | native `frames` |
| `link-kept` | drop the `invalidate` call | native `idle` |
| `no-observer` | drop `ak_motion_observe(w, true)` | native `setting` |
| `vet-warning` | `(^Window)(rawptr(w))` to `w` in `window/close_request.odin` | the vet gate |

## The task `verify:motion`

Since the split into two tasks, `verify:motion` opens no window: it runs the vet gate, the tests, the judgement of the
stall under injected times, the selected window cases and the controls a test can judge. `smoke:motion` (`check.py
--smoke`, holds the screen) runs the native scenarios and the `mode-literal`, `link-kept` and `no-observer` controls.
The stall passes on one capped gap followed by a later tick (`tests/motion/consumer/stall.odin`); tick counts per turn
and the lower bound against wall time are no longer asserted. The text below is the original design.

Add to `mise.toml`, after `verify:draw-helpers`:

```toml
[tasks."verify:motion"]
description = "Verify the frame clock, the reduce-motion setting and the visibility sample: vet output, checked and speed tests, native scenarios on a nonactivating window and mutation controls"
depends = ["build:raven"]
wait_for = ["verify:draw-helpers", "verify:window-capture"]
env = { MTL_DEBUG_LAYER = "1" }
run = "python -B tests/motion/check.py"
```

Add `wait_for = ["verify:draw-helpers"]` to `verify:window-capture`. Append `"verify:window-capture"` and `"verify:motion"` to
`[tasks.test]` `depends`. Add to `verify:packages`, after the `tests/draw_helpers/consumer` line:

```sh
production_deps tests/motion/consumer --require window --require metal --forbid status_item --forbid scene_paint --forbid bridge --forbid ui --forbid popup
```

`check.py` follows `tests/draw_helpers/check.py`: private run directory, one log per command, `manifest.json`, stop at the
first failure, no retries. Its gates, in order:

1. **Tools**: macOS, `odin` at `dev-2026-12`, `.raven/raven`.
2. **Hygiene**: `frame_clock.odin` and `reduce_motion.odin` import nothing; `main.odin` of the example has no `AppKit`,
   `core:sys/darwin` or `objc_send`; no `NSTimer` or `CVDisplayLink` in the four new production files.
3. **Vet**: `odin build window -vet -build-mode:test` and `odin build tests/motion/consumer -vet` exit 0, and no output line
   contains `Warning:`. The linker's lowercase `ld: warning:` about `-lobjc` is not from Odin and does not count.
4. **Tests**: both test files, `-o:none` and `-o:speed`, `-vet`, one thread, bad memory fails, exact test count.
5. **Native scenarios**: both modes, one process at a time, 20 s limit each. Exit 0 and a last line `PASS name`, or the
   `SKIP move` line, recorded in the manifest as `display_move: false`.
6. **Controls**: exactly 13. `vet-warning` must build with exit 0 **and** print `Warning:` naming `g_close.windows`.
7. **Unchanged sources**.

Build scenarios and controls in parallel (four at a time) and keep only native runs serial.

## What each consumer will replace

| Consumer | Today | Will use |
| --- | --- | --- |
| Bukko `canvas_window` visibility | `win.bd_sample_visible(h.w)`, `odin/canvas_window/host.odin:508` | `current_visibility(w) != .Visible`, or `Hooks.visibility` |
| Bukko `canvas_window` motion | `core_motion_tick` from the 0.02 s timer, `host.odin:509`, `motion_input.odin:86` | `Hooks.frame_tick` with `tick.time_us`; answer `motion.running(&s)`; start the clock where a pan or pulse begins. The timer stays for its other work: GPU slots, thumbnails, edits |
| Bukko `canvas_window` setting | `opts.reduce_motion` only, `host.odin:700` | `opts.reduce_motion \|\| reduced_motion(w)`, updated in `Hooks.reduce_motion` |
| Bukko `reader_window` sample | `isMiniaturized` and `occlusionState`, `odin/reader_window/host.odin:437` | `v := current_visibility(w)`, then `core_native_state(c, v == .Hidden, v != .Visible)` |
| Bukko `reader_window` observers | Three observers and their block, `host.odin:675` | `Hooks.visibility`. The hook waits for two health ticks before `.Covered`, so suspension comes up to about 0.2 s later |
| Emaki `strip_layout` transition, `strip_controller` glide | Time supplied by the caller | Candidate for `Hooks.frame_tick`. How `strip_window` paces these frames was not traced |
| Emaki `space_editor` flight | `tick(host, elapsed_ms)`, `odin/space_editor/input.odin:741` | Candidate, for a host that drives it |
| Emaki 0.02 s timers in `drawing_window`, `mac`, `diagram_window`, `rich_editor`, `strip_window` | They poll pending GPU work, not animation | **Keep.** The frame clock is the wrong tool for them |
| Emaki `composer/journey/main.odin:127`, `diagram_window/journey.odin:98` | `isVisible` and `occlusionState` in test journeys | `current_visibility(w) == .Visible` |
| Emaki `workspace_host/inert.odin:61` | `occlusionState` of an **unattended** window | **Keep.** It is an independent witness, and `current_visibility` always says `.Hidden` there |

Both reader and canvas can then drop their direct AppKit reads for visibility. This slice changes neither.

## Left open

- **A real settings change was not exercised**, and no check may change the user's setting. The real value is read, and
  the route is tested with a scripted value and a notification posted inside the process.
- **Real display changes are only partly exercised.** `move` moves the window by code between two connected 60 Hz
  displays and back; it ran (`display_move: true`) on the implementation machine, and is skipped where only one display is
  connected. Not exercised: different refresh rates, variable refresh,
  unplugging or sleeping a display, mirroring, a drag by hand. A change of interval is covered by the scripted clock.
- **macOS before 14** has no clock. That path is tested with `fail_clock` only.
- **A locked screen or a sleeping display** during `verify:motion` fails the native scenarios. That is a refusal, not a pass.
- **Clock and setting in unattended windows**, and more than one clock per window.
- **Emaki and Bukko adoption**, including `frame_tick` through wrappers such as `scene_paint`'s hooks.

## Implementation evidence

All exit 0: `verify:motion` (8 tests in both modes, 5 native scenarios in both modes, 13 controls, `display_move: true`),
`verify:window-capture`, `test:window` (322 tests), `verify:resident-window`, `verify:window-retirement`,
`verify:accessibility`, `verify:packages`, `verify:draw-helpers`, `verify:close-request`, `verify:unattended-window`,
`verify:resident-unattended`. `mise run test` as a whole was not run. No Lean or Quint model was added, for the reason in
[What proofs must establish](#what-proofs-must-establish).

## Gekko gaps

None from this slice. Duplicated between Emaki and Bukko: nothing replaceable (see *No easing package* under
[Decisions](#decisions)).

## Design evidence

Machine: macOS 26.5.2, two 60 Hz displays. All windows were nonactivating.

| Question | Result |
| --- | --- |
| Does the window's own link fire at the display rate? | Yes: 59 to 60 ticks in 1 s, interval 16,666 us |
| Which run-loop mode value works? | Only the exported constant. With an equal literal: 0 ticks, no error |
| Stop and close inside a tick | No later tick, also after running the loop 0.3 s beyond `run` |
| Pause, order out, miniaturize | No ticks; animation time continued from where it was |
| 500 ms stall | One tick, 29 or 30 frames missed |
| Move to the second display and back | Ticks continued, time stayed monotonic. AppKit briefly reported the window as not visible, so the link was made anew |
| Is the link dead after stop? | Its timestamp no longer moves. Without `invalidate` it does |
| Settings notification | Heard in the same call; a change without a notification was heard by the health tick |
| Existing window tests with the prototype | 316 passed, including the two clock tests, with no vet warning. Removing the second `stamped` reset came later; after it only the three prototype tests were run again |
| Controls | All 13 changes were tried by hand and had the stated effect; `mode-literal` was seen in the `move` script, not `frames`. `gap-counted` passed at first, because of a second reset that is now gone |
| `verify:window-capture` with the repair, in a temporary copy | Exit 0 in full: models, eight witnesses, three native runs. Unrepaired, it reproduced the reported error |
| `wait_for` in the installed mise | Orders two tasks of one run, and is ignored when the other task is not part of the run |

Not run at design time: the final example, `check.py`, `verify:motion`, `verify:resident-window`, `verify:window-retirement`,
`verify:accessibility`, `verify:packages` and `mise run test` with this change.

## Implementation instructions

1. Read `prototype/edits.patch` and the prototype files, or work from this document. Do not copy `probe-consumer.odin` or
   `probe-link.m`; they are measuring tools.
2. Add `window/frame_clock.odin` and `window/reduce_motion.odin` following [State rules](#state-rules). Keep them free of imports.
3. In `window/types.odin`, append the two hooks, the two backend entries, and the `clock` and `motion` fields. In
   `window/appkit.odin`, add `clock_link` to `Native_State`.
4. In `window/session.odin`: add both config checks to the condition in `window_begin`; call `window_motion_seed(w)` right after
   `w.init_entered = true`; call `window_frame_clock_end(w)` after `w.callbacks = false` and before `w.b.quiesce` in `window_stop`.
5. Add `window/frame_clock_darwin.odin`: `ak_frame_clock` and `imp_frame_tick`. Check `respondsToSelector:`, retain the link, use
   `NS.RunLoopCommonModes`, compare the sender with `clock_link`, use `targetTimestamp` as the time and
   `targetTimestamp - timestamp` as the interval, and drop non-finite values.
6. Add `window/reduce_motion_darwin.odin`: the reader, `MOTION_NATIVE_TEST_HOOKS`, the observer pair with
   `AK.WorkspaceAccessibilityDisplayOptionsDidChangeNotification` on the **workspace's** notification center, and the callback.
7. In `window/classes.odin`, register `gekkoFrameTick:` and `gekkoDisplayOptionsChanged:` on the delegate class, and call
   `window_frame_clock_sync(w)` after both `window_visibility_poll(w, false)` calls.
8. In `window/backend.odin`: add both entries to the three attended backends, not to the unattended one. Observe right after
   `setDelegate:` in `.Delegates`. Remove the observer in `ak_detach`, before the delegate slot is cleared. Guard both with
   `!w.config.unattended` (the prototype does not guard the removal). End `ak_health_tick` with the setting poll and the sync.
9. Add `current_visibility`; make `ak_visibility` return `.Hidden` without a native window; change the comment on
   `bd_sample_visible` and nothing else about it.
10. Extend `window/fake.odin`. Then run `odin test window -vet` before going on.
11. Write both test files. `clock_sequences`, `clock_step_table` and `motion_setting` exist in the prototype; the other tests
    do not. Keep the oracle free of production state.
12. Write the example, its driver and `tests/motion/check.py`.
13. Repair `tests/window_capture/check.py` and edit `mise.toml` as given above. Keep every existing task.
14. Document the three features in `README.md` after *Visibility*, with the macOS 14 limit and the start-returns-false rule. Add a
    short *Motion* section to `window/design.md` that points here.
15. Run `verify:motion`, `verify:window-capture`, `test:window`, `verify:draw-helpers`, `verify:close-request`,
    `verify:resident-window`, `verify:window-retirement`, `verify:accessibility` and `verify:packages`. Because the backends change, also run
    `verify:unattended-window` and `verify:resident-unattended`. Run tasks that open windows one after another. Report every exit
    status and log, and whether `move` ran or was skipped.
16. Update the status line and [Left open](#left-open) with what was really exercised.
