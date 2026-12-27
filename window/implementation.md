# Window session implementation record

Scope: `window/` only. Package `window` (Odin dev-2026-12, macOS AppKit and MetalKit) factors the tested `bridge/demo/main.odin` shell into a reusable library for native Emaki and Bukko. It depends on `../metal` and toolchain bindings only. It owns no editor data.

## Verification

The coordinator observed 62 passing windowless tests, a 33-theorem Lean
audit and 100 successful Quint replays. The live `--smoke` check opened
an 800 × 600 point window, resized it to 920 × 680 points at scale 2,
verified pointer and scroll callbacks, waited for GPU completion and
closed. Run `mise run smoke:window` to repeat this check on a Mac.

## Files

| File | Role |
| --- | --- |
| `types.odin` | Public vocabulary: `Config`, `Hooks`, `Native`, `Pointer`, `Scroll`, `Key`, `Metrics`, `Frame`, `Result`, `Failure`, `Phase`, `Slot`, the `Backend` operation table and the `Window` per-run state. |
| `session.odin` | Platform-independent lifecycle: validation, ordered acquisition, init entry, go-live, loop begin/end, the single stop gate, dispatch gating and deferral, the frame transaction, drain, timeout and cleanup. Tests and replay call exactly these procedures. |
| `frame.odin` | GPU accounting (`Gpu_Stats`, checked nonwrapping counters, `gpu_record`, acquire-read snapshot), metrics validation and `frame_decide`. |
| `input.odin` | Coordinate mapping `to_top_left` / `from_top_left` / `contains`, modifier decoding, focus deduplication. |
| `appkit.odin` | `run`, the nested-run guard, `Native_State` and public controls (`request_display`, `request_close`, `native_view`, `native_window`, `gpu_snapshot`, `current_metrics`). |
| `backend.odin` | Production `Backend`: native slots, loop stop and wake, fronting, sampling, frame begin/attach/commit, completion block, health timer. |
| `classes.odin` | The cached MTKView subclass (events, responder status, text-client mode) and the reusable window delegate class, the nonretaining session ivar and its checked binding. |
| `synthetic.odin` | Smoke helpers that send native events directly to this window's view only. |
| `fake.odin` | Fake backend with an ordered ledger and scripted failures, used by tests and replay. |
| `window_test.odin` | Windowless tests. |
| `lifecycle.qnt`, `replay/main.odin` | Finite lifecycle model and the Odin replay runner. |
| `Coordinates.lean` | Exact-arithmetic coordinate proofs. |
| `demo/main.odin` | Interactive demo and the `--smoke` script. |

## Behavior carried over from the tested demo

* `NS.Block_createLocalWithParam(&w.gpu, gpu_completed)` with a nil check and a balanced `->release()` (completion block and timer block).
* GPU completion before destruction: the renderer and block are released only after `finished = submitted`; cleanup is refused while work is outstanding, and a drain timeout is a sticky failure that keeps resources.
* Loop wake: the stop gate calls `stop(nil)` and posts one prepared `ApplicationDefined` event at the front, created before `run`, at most once and only for an entered loop. Nothing is posted as input.
* Early close detection: a loop return without a recorded stop is `Loop_Exited`; the demo treats a close before its final stage as failure.
* `setReleasedWhenClosed(false)`, owned window delegate, embedded stable `OdinViewDelegate`, paused view with `enableSetNeedsDisplay`, drawable and render pass read from one view cycle and never cached.

## Decisions and deviations from `design.md`

* **Backend seam.** Native effects sit behind `Backend`. This is how the windowless tests, the Quint replay and production share one lifecycle. The production backend is the only code that touches AppKit.
* **Delegate detachment timing.** The stop gate pauses the view and invalidates the timer but leaves the MTK delegate attached. It is removed in `ak_detach` after the loop returned and dispatch depth is zero, so a draw callback that requested the stop is never freed under itself. This realises "defer teardown until native dispatch unwinds".
* **Window delegate.** A private `GekkoWindowDelegate` NSObject subclass with a session ivar replaces `window_delegate_register_and_alloc`, which returns nil on repeated registration. It is registered once per process; a pre-existing unrelated class of that name is never reused.
* **Class cache.** View classes are cached by `(Key_Mode, installer identity)` with unique private names (`GekkoWindowView<n>`). The library adds its selectors first, then runs the installer, so a collision on a reserved selector fails in the installer and the unregistered pair is disposed. Text-client mode omits `keyDown:` and `acceptsFirstResponder`; `verify_text_client` requires both as local overrides plus `NSTextInputClient` conformance.
* **Lifecycle slots.** Five ordered slots (renderer, completion block, window and view, delegates and tracking area, timer). A failing slot rolls back its own partial resources inside `ak_acquire`; the core releases only fully acquired slots, in reverse order, once.
* **Focus.** Effective focus is key window and first responder, re-read from the native objects on every notification and deduplicated (`focus_update`). Loss is delivered to the host as `focus(false)` before it can clear its own state.
* **Resize delivery.** Geometry notifications mark metrics stale and invalidate; the tuple is reconciled against the actual texture inside the draw cycle (up to three resamples), published before `resize` is called, and a close or invalidation inside the callback is honoured.
* **Hover.** One tracking area (MouseMoved, MouseEnteredAndExited, ActiveAlways, InVisibleRect) delivers Enter, Leave and Move; Leave does not end capture.
* **IME.** The host calls `ime.attach(native.view, &session)` in `init` and `ime.detach(native.view)` in `close`, which runs before the view slot is cleared and released. The window package does not import `ime`.
* **Smoke synthetic events.** `synthetic.odin` sends `mouseMoved:`, `mouseDown:`, `mouseDragged:`, `mouseUp:` and `scrollWheel:` directly to the demo's own view (constant selectors, never posted). Scroll uses `CGEventCreateScrollWheelEvent2` (pixel units, vertical −37, horizontal 23), wraps with `eventWithCGEvent`, and releases the CG reference. Scripted events are recognised by the identity returned from `synthetic_event`.
* **Process watchdog.** The demo's joined, cancellable thread never touches AppKit; it calls `os.exit(1)` after 35 s.

## Model and replay notes

`lifecycle.qnt` keeps the columns listed in its header and the invariants `resources`, `lifecycle` and `gpu` under `safe`. The replay sets only inputs on the fake backend and the probe hooks, calls the production procedures, and derives the effect bitmask from independent counters. A repeated effect sets a bit no model row can match. `--negative` rebuilds the expected `begin` row from literal model values, requires acceptance, then increments each column in turn and requires rejection. Unwinding of truncated traces completes outstanding fake GPU work and goes through `window_unwind_begin` and `window_cleanup`.

Properties the model abstracts and tests cover instead: metrics and coordinates, class registration, native dispatch, the drain deadline clock (`window_drain_blocking`) and the production backend.

## Coordinate proof notes

`Coordinates.lean` defines `fx`, `fy`, `gx`, `gy` and the pair maps `F`, `G` over `Int`. It proves both compositions are identities, translation invariance, unchanged horizontal and negated vertical displacement, the half-open equivalence `0 ≤ x < W ∧ 0 ≤ y < H ↔ a ≤ u < a + W ∧ b < v ≤ b + H`, top-left inclusion and right and bottom exclusion, and componentwise scaling by distributivity (`fx_scale`, `fy_scale`, `F_scale`, `contains_scale`). Scaling holds for every integer `k`; the containment corollary requires `0 < k`. Backing scale is absent from every definition. No lemma is admitted. Floating-point rounding, native transforms and event delivery are covered by `window_test.odin` and the smoke run, not by the proof.

## Corrective pass (review.md findings 1–6)



* **1 `ak_front`**: rechecks `w.stopped` after `makeKeyAndOrderFront`, `makeFirstResponder` and `activate`, and a `false` result caused by a host-requested close returns true. `window_go_live` records `Failure.Front` only when the session is not already stopped.
* **2 native-close teardown**: `ak_release(.View)` now unbinds the view, clears the window delegate and calls `setContentView(nil)` before releasing the view, so the native-close path matches `bridge/demo`. `ak_close_native` still closes only a still-open window. Stale `ak_detach` comment fixed.
* **3 trampolines**: scoped autorelease pools in `imp_become_first_responder`, `imp_resign_first_responder` and `ak_drawable_size_will_change`; `ns.window != nil` guards in the responder IMPs; `focus_apply` returns before `focus_update` when `!deliverable(w)`.
* **4 hardening**: `ak_frame_begin` skips when `ns.window == nil` and treats a non-finite drawable size as stale; `window_frame_cycle` fails with `Submission` before calling `draw` when `submitted == max(u32)`. The unused `Failure.Class/Window/Tracking` variants are kept for API compatibility.
* **5** the `libobjc` foreign block is now `@(private = "package")`.
* **6** new `corrective_test.odin` (4 tests): close inside `front` is clean (`None`/`Requested`, no sample/display/loop), plain front failure still reports `Front`, saturated counter never calls `draw`, gated focus neither delivers nor mutates. `Fake` gained `front_script`. Smoke ignores non-scripted pointer and wheel input and checks both requested scroll axes. Dedicated tests for repeated resize exhaustion, recursive drawing and detached responder dispatch remain open.

## Waker (`waker_darwin.odin`)

The native steps are behind `Waker_Ops` with a thread-local seam, as in the timer; a signalling thread has no seam and always uses the native steps. `CFRunLoopSource` was chosen because it is coalescing and cancellable: after `CFRunLoopSourceInvalidate` on the performing thread no perform follows. The foreign declarations are those of `core:sys/darwin/CoreFoundation`.
