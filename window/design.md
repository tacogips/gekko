# Gekko native window session

Target Odin dev-2026-12 on macOS, AppKit and MetalKit. Extract the native shell from `bridge/demo/main.odin` into package `window`. Use `../metal` and toolchain bindings only. Neither application, bridge, ui, text, ime nor Raven belongs in the library dependency graph. The host owns all documents, selection, composition, hit testing, capture, bindings, undo, layout and scene storage. One blocking main-thread session owns one window and the application loop. Reject nested runs, a running external loop and off-main calls before acquisition. Support sequential sessions with fresh instance state.

## Behavioral sources

These are contracts observed in local Rust sources. The tested Odin demo supplies the native implementation pattern.

| Source | Behavior to preserve |
| --- | --- |
| Cargo registry `gpui-pre-macos-0.3.14/src/events.rs` 136–153, 269–339 | Distinguish modifiers, hover and pressed movement. Flip position into top-left coordinates. Preserve both signed scrolling axes and distinguish precise deltas from lines. |
| Same crate, `src/window.rs` 2726–2746, 3351–3382, 3404–3428 | Track the visible rect for moves and enter/exit. A screen transition can change scale independently of content size. Verify actual key status on notifications. |
| `../emaki-legacy/crates/emaki-gpui/src/kit/code_editor.rs` 394–416 | Focus controls cursor display. Mouse, scroll and key handlers coexist with a separately attached text input handler. |
| `../bukko-legacy/src/ui/app_layout.rs` 364–386 | Drag movement differs from hover. Release outside the original target still ends pane manipulation. Key capture is application policy. |

Keep the demo's demand-driven drawing and explicit ownership. Do not port GPUI's scheduler or Rust shared ownership. Use `.raven/bindings` as the signature reference for AppKit, MetalKit, Metal, Foundation, ObjectiveC and CoreGraphics. Import the native Odin packages as in the demo.

## Host interface

Proposed split within this directory: `session.odin` holds lifecycle decisions and resource bookkeeping, `appkit.odin` the loop and registered classes, `input.odin` conversions and responders, `frame.odin` frame validation and completion. Tests and replay drive the same procedures. The following are interface sketches, with the common leading arguments `w: ^Window, user: rawptr` implicit on instance callbacks.

| Entry | Contract |
| --- | --- |
| `run(config: Config, hooks: Hooks, user: rawptr) -> Result` | Copy hooks and scalar options. Borrow title and user storage through return. Config supplies positive finite initial point size, title, activation choice, class extension and key mode. Result contains first failure, close reason, final submission counts and bounded owned diagnostic bytes. |
| `extend_class(cls: NS.Class) -> bool` | Optional process-lifetime installer on an unregistered subclass. No instance state. |
| `init(native: Native, renderer: ^gm.Renderer) -> bool` | Once after view binding and before fronting. Native contains borrowed window and view pointers. Attach host facilities here. |
| `resize(metrics: Metrics)` | Initial valid size before first draw, then changes to logical size, backing scale or drawable extent. |
| `pointer(event: Pointer)`, `scroll(event: Scroll)`, `key(event: Key) -> bool`, `focus(active: bool)` | Synchronous main-thread delivery. Key result means consumed. Other handlers return void. |
| `draw(frame: Frame) -> bool` | Required. Encode a complete frame into the supplied buffer. False fails the session without submission. |
| `quiesce(reason: Reason)` | Optional. Once after native input detaches and the active callback returns, before waiting on GPU submissions. Revoke outstanding interaction or publish cancellation. Keep renderer, user state and submitted resources alive through normal cleanup. |
| `close(native: Native, reason: Reason)` | Exactly once if init was entered, including false return. Undo partial host initialization and detach native extensions. No callback if startup failed before init. |
| `request_display(w)`, `request_close(w)`, `native_view(w)`, `gpu_snapshot(w)` | Main-thread controls, borrowed view and progress for the host and demo. Close only signals stop. Snapshot exposes submitted, finished, completed and failed counts. |

Require init and close as a pair, using no-op defaults when absent. Only the installer survives a run. Store the session at a stable address through teardown. Never copy initialized owners. Restore Odin context in each C trampoline, use scoped autorelease pools, and invoke host code with the saved main-thread context. No borrowed event, frame or temporary string may escape its call. Native handles may be used from init through close on the main thread. The host must leave delegates, responder installation, view orientation, drawable configuration and submission under library control.

## Class construction and IME

Allocate a fresh MTKView subclass and add a private nonretaining session pointer ivar before registration. Use pointer size, log2 alignment, encoding `^v` and verified offset access. Bind after initialization. Resolve every IMP through its receiver, reject nil or stale bindings and check the expected view. Use typed `proc "c"` IMPs with self and SEL, matching NSResponder metadata including BOOL. Check each addition. Reserve mouse, wheel, key-up, flags and become/resign selectors for the library.

* In normal mode add `acceptsFirstResponder` returning true and `keyDown:` forwarding to the host. An extension must not redefine them.
* In text-client mode omit **both** selectors. Require the installer to call `ime.install(cls)` per `../ime/design.md` before registration. Verify the two local methods and protocol installation. The adapter alone interprets key-down once. No wrapper, super redispatch, event monitor or parallel insertion. Host commands go through the IME command hook. Key-up and flags still reach the window hook.
* On collision or failed installation dispose the unregistered pair. Register only on complete success. Cache registered classes by immutable mode and installer identity with unique private names. Never dispose registered classes or reuse an unrelated class by name. Use a reusable NSObject delegate class with a per-instance session slot. AppKit's `window_delegate_register_and_alloc` helper returns nil on repeated registration of the same name.

In init the host calls `ime.attach(view, &session)` with its own stable storage. It resolves composition on focus transfer and calls `ime.detach(view)` in close before destroying that storage. Keep the binding live throughout nested interpretation. Defer teardown until native dispatch and host callbacks unwind. Native view access supports caret conversion via view → window → screen and inverse hit queries. No text client implementation is required to build window.

## Acquisition and shutdown

1. Validate config, enter an autorelease pool, borrow shared NSApplication and verify the policy. An ordinary window can promote the process to Regular once. A progress window leaves an existing Regular process alone. Initialize `gm.Renderer` once. Copy any nonempty init error into Result and delete the returned string with its allocator. Encoder error literals are borrowed. Acquire a completion block with `NS.Block_createLocalWithParam(&gpu, gpu_completed)`. Check nil. Foundation's `Foundation_extras_block.odin` copies the local block. Balance the owned reference with `->release()`.
2. Obtain classes, alloc/init a buffered titled, closable, resizable, miniaturizable window, immediately set `releasedWhenClosed=false`, then alloc/init the subclass with the renderer device. Record only successful init results. Configure `gm.PIXEL_FORMAT`, sample count one, auto-resize drawable, paused true and enableSetNeedsDisplay true. Attach content, tracking area and delegates. Own the window delegate strongly. `MetalKit_extras.odin` associates a proxy but borrows the OdinViewDelegate pointer. Keep that struct embedded and stable.
3. Enter host init with normal callbacks gated. Record entry before invoking it. Latch invalidation or close during init. On success enable dispatch, front the window, make the view first responder, sample metrics and request display. Recheck stop after each reentrant native call. Skip run if already closing. Otherwise enter NSApplication.run. On the first running turn that requests activation, an inactive ordinary process asks once. A refusal leaves the window usable. A return without a recorded stop is failure.
4. WindowWillClose, requested close and failures share one stop gate. Record native closure separately to avoid closing twice. Disable new input, display and submission immediately, pause and detach MTK delivery, invalidate internal timers. If the loop is active call `stop(nil)` and post a benign ApplicationDefined wake event at the front so an idle loop returns. Check wake creation, preparing it before run. Never post input. Defer native destruction until run returns and dispatch depth is zero. Preserve the first error even if close was already requested.
5. Unwind every acquired prefix through one idempotent path. Disable the window delegate, remove the tracking area, clear delegate backlinks and drain GPU work. Invoke host close with the renderer and view still valid, then clear the view slot, disconnect content and close any still-open window with callbacks disabled. Destroy the renderer only after drain. Release owned tracking area, delegate, view, window, blocks and retained timer references exactly once, clearing slots. Drain the outer pool last. Shared application, autoreleased events and registered classes have no per-session release.

A main-thread health timer checks async failure even while clean and retries pending drawable misses at bounded frequency. It never requests clean frames. Use the same checked local block construction for timers, invalidate before releasing blocks and retain scheduled timers if kept beyond their pool. A close requested inside draw or resize prevents that frame's commit. A close inside init still pairs with close. No ordinary callback after stop, including synthetic blur. The close hook must end outstanding host interactions.

## Events and metrics

Enable mouse moved events and add one NSTrackingArea owned by the view as event recipient, with MouseMoved, MouseEnteredAndExited, ActiveAlways and InVisibleRect. The visible rect follows resize. Deliver Enter, Leave, Move, primary Down, Drag and Up distinctly, including click count where defined and modifier flags. Never clamp or discard outside drag/up. Leave alone does not end capture. Window key changes and successful responder become/resign update effective focus (key and first responder). Deduplicate changes. On loss notify the host so it can cancel capture before clearing focus. Recheck key and responder state after fronting.

For each event convert locationInWindow with `convertPoint_fromView(loc, nil)`. With unflipped bounds origin (a,b), width W and height H, map local (u,v) to **(u−a, H−(v−b))** in f64 logical points. Reject invalid extents, nonfinite operands or results. Never multiply input by backing scale. Inverse for synthetic events and geometry is (a+x,b+(H−y)), then `convertPoint_toView(local,nil)`. The host may narrow once after range checking.

Scroll carries point, finite scrollingDeltaX/Y unchanged, precise flag, phase, momentum phase and modifiers. Preserve zero phase transitions and line units. Do not flip the delta with the position or reapply natural scrolling. Key events expose Down, Up and FlagsChanged, hardware keyCode, native flags, repeat for down and a call-scoped NSEvent. Read only properties valid for the kind. Forward unhandled normal keys once to the next responder. Never derive text from key codes.

Observe drawableSizeWillChange, window resize, screen and backing property changes. Mark metrics stale and invalidate. Resample bounds, window backingScaleFactor and drawableSize together before dispatch, checking finite positive logical dimensions and scale and representable positive pixel sizes. A collapsed view suspends drawing until recovery. Reconcile against actual texture dimensions before draw. Use actual pixels for projection, never assume exact W × scale after rounding. Publish a changed tuple before calling resize, coalesce duplicate notifications and retry if the callback changed geometry.

## Frame transaction and GPU lifetime

Coalesce invalidations with a dirty flag. Mark dirty initially, on resize, exposure and input changes or explicit request. Clear the consumed request before calling out so nested invalidation survives. Prevent nested draws. Defer another setNeedsDisplay until dispatch returns. During each live draw use a fresh pool and one view cycle. Skip nil pass, drawable or texture, zero extent, mismatched attachment zero or stale size with dirty retained. Resume on geometry change or bounded retry. Reject incompatible device, pixel format or sample count. Never reuse a prior drawable.

Require Ready renderer, command buffer from its queue, matching device and NotEnqueued status. Frame borrows renderer, buffer, pass and Metrics and offers the next submission number. The host may use `gm.encode_quads` and must end encoders, leave the target intact and never enqueue, present, commit or release the buffer. Recheck status and stop before presentation. Nil buffer, encoding failure or violated contract fails the run. Abandon unsubmitted work without incrementing counters.

Present the matching drawable, add the completion block, increment submitted **before** commit, then commit exactly once. Use checked nonwrapping atomic counters. Metal's C callback restores default context, uses a pool and touches only stable GPU accounting. Count Completed as success and every other status as failure. Claim the first diagnostic atomically, copy bounded bytes while live and publish readiness. Increment finished last as the final shared access. No AppKit, user pointer or frame capture. Read finished with acquire semantics before inspecting results. A consistent settled snapshot requires finished = submitted = completed and failed = 0 with no new submission during the sample. A total count alone cannot identify a particular frame while later submissions remain outstanding.

After stopping, freeze submitted and wait for finished = submitted before freeing any GPU-dependent state. Check errors again after the barrier. At five seconds mark drain timeout as failure. Unlike a break straight to renderer destruction, continue draining safely in the library. The standalone smoke executable may use a process-only watchdog to exit nonzero on a stuck drain without running unsafe destructors. Never return a live callback pointer into expired stack storage.

## Acceptance and failure injection

Windowless Odin tests use a fake native backend with an ordered acquisition and release ledger. Run the production lifecycle and submission gates. Never start NSApplication, create a window, post input or require a GPU. Inject failure at each allocation, registration, binding, timer, init and first-responder step. Assert only acquired resources released once, detach before release, close iff init entered, no run on early stop and no double stop/wake. Cover repeated sessions, nested run refusal, close from each callback, duplicate native close, unexpected loop exit, stale callbacks, timeout then late completion, failure on the last completion, immediate completion during commit and two out-of-order completions.

Exercise invalid frames, stale attachment retry, no clean redraw, resize during draw, scale-only changes, minimize/restore and dirty requests inside draw. Check nonzero origins, fractional sizes, edges, outside drags, NaN, infinity, scroll units and signs, modifier changes, repeated focus loss and key consumption. On disposable windowless classes use a stub installer to claim both IME selectors, verify a single dispatch and collision rejection, then test inert detached callbacks. Do not import an editor for this fixture.

### Demo and smoke

`demo/main.odin` owns only sample geometry and counters. Interactive mode draws via gm and responds to input. Reject unknown arguments with exit 2. In `--smoke` suppress activation, arm an independent main-loop timer before waiting for frames and measure a monotonic 20-second deadline. Retain timer state until invalidation and release its local block in close. A process deadline covering startup and drain must also fail a stalled loop. Use a joined, cancellable demo-only watchdog with no AppKit access or an owning coordinator timeout.

1. Require a settled initial submission. Change this window's content size by a known nonzero amount. Wait for a distinct resize callback and matching new draw with positive pixels and scale.
2. Construct native mouse events using the inverse mapping and own window number. Send Move, Down, Drag outside the starting target and Up directly via constant responder selectors on this view only. Assert ordered callback kinds and expected coordinates within 0.01 point. For scroll use CoreGraphics `EventCreateScrollWheelEvent2` with distinct signed axes, wrap via `AK.Event.eventWithCGEvent`, verify nonzero native deltas, send `scrollWheel:` directly and balance the CG create reference. Check received axes and precision against the native event. No global injection, cursor movement or posted synthetic input. Distinguish scripted events by native identity during synchronous delivery.
3. Change visible geometry from the observed inputs, request display and record the draw's proposed sequence, metrics and input revision. Require the sequence actually submitted and all submissions settled successfully. Set Closing before closing the native window. Require windowWillClose, close hook once, successful run result and final settled nonzero counts. Any early close, unexpected return, missing observation, timeout or GPU error exits 1. Only full success exits 0. Completion proves command execution, not screen visibility.

### Quint and Odin replay

In `lifecycle.qnt` use finite phases New, Starting, Live, Stopping, Draining and Closed. Bound acquisition to an ordered prefix (renderer, completion block, view resources, delegates/tracking, timer), submissions to two and callback depth to one for the model. Track init entered, close count, dirty, dispatch, loop entered, wake count, failure, acquired and released masks, submitted, finished, completed, GPU failures, last op, arg and per-step effects. Retain previous counters and phase for transition checks. Keep production counters unrestricted by model bounds.

Actions cover begin, acquire or fail next, enter init, accept/reject init, start loop, invalidate, skip, draw success or failure, request close during callback, unwind, native close, stop again, finish success/error, poll, drain timeout and cleanup. Permit completion while live or draining only with outstanding work. Include rejected late input and repeated cleanup as observable no-ops. Model timeout as sticky failure with outstanding resources retained.

`safe` requires the following on every row.

* Released is a subset of acquired, no slot releases twice and no use follows release. Live implies complete acquisition and successful init. Ordinary delivery and new submission require Live. Stop is irreversible, with at most one wake and only for an entered loop.
* At action boundaries completed + GPU failures = finished ≤ submitted ≤ 2. Each commit increments submitted once. Skips and failed encoding never submit. No renderer or completion block release with outstanding work. Failure never clears.
* Close count is at most one, requires init entry and zero callback depth, and equals the init-entry bit in Closed. Closed has no live resources, delegates, timer or dirty request and finished = submitted. Successful closure excludes any failure. Eventual cleanup depends on dispatch returning and all committed handlers finishing.

Follow `ui/replay/main.odin` and pinned `vendor/raven/quint-odin/replay.odin`. In `replay/main.odin` import q from `../../vendor/raven/quint-odin`. Build `q.Model(Sut)` with selector `op`. Start a fresh production session with fake effects per ITF file. Decode only action arguments using `q.integer` and domain checks. Execute the actual Odin procedures, observing callbacks and releases independently. Never assign expected state to the implementation. Compare every modeled field including prior values and effects through matches on init and every subsequent row. Fail unknown operations, malformed arguments and divergence. After comparison unwind even truncated traces with fake completions and check the tracking allocator. Return 0 for agreement, 1 for failure, 2 for usage and 3 for memory errors. Include a deliberately mutated expected column as a negative test.

### Lean coordinate contract

In standalone `Coordinates.lean` use signed Int coordinates in arbitrary common subpoint units, so fractional dyadic inputs can be represented exactly. Define forward F and inverse G by the formulas above. Use core arithmetic and omega to prove both compositions are identity for arbitrary signed points including outside drags. Prove translation of point and origin together preserves F, horizontal displacement is unchanged and vertical displacement negated. For positive W,H prove the exact half-open equivalence

```
0 ≤ x < W ∧ 0 ≤ y < H  ↔  a ≤ u < a+W ∧ b < v ≤ b+H
```

where (x,y) = F(u,v). Derive top-left inclusion and right/bottom exclusion. Prove positive integer scaling of all local coordinates and bounds scales F componentwise by distributivity. Backing scale alone does not enter F. No admitted lemmas. The proof concerns exact arithmetic after AppKit conversion. Floating-point rounding, native transforms and event delivery require tests.

## Coordinator verification plan

Run sequentially in the foreground from the repository root in the pinned mise environment. These are planned checks, not results. Use the existing local CLI built by `mise run build:raven`. The pinned `vendor/raven/cli/quint.odin` builds the selected runner under `.raven` and reports its trace directory. Preserve each complete stdout/stderr log under `.raven/window-logs/`, record its absolute path and terminal exit status, and retain the ITF path and seed. Missing terminal status or incomplete output cannot pass.

```sh
odin test window -out:.raven/window-test
.raven/raven quint check window/lifecycle.qnt
RAVEN_RUNNER=window/replay .raven/raven quint test window/lifecycle.qnt safe 100 60 12345
.raven/raven lean prove window/Coordinates.lean
odin build window/demo -out:.raven/window-demo
```

Seeded replay samples traces. Add bounded TLC verification of safe from a scratch directory under `.raven` using absolute CLI and model paths, recording the depth separately. Only the coordinator runs the full suite and the window-opening `.raven/window-demo --smoke` in a graphical session.

## Release failure report (`Config.report_release_failure`)

Off by default. The `.Renderer` release runs the checked renderer teardown and, when its final fence cannot be established, releases without it (the drain barrier covers the window's own work). With the option on, that outcome is also recorded as `.Gpu` with the diagnostic `renderer teardown fence failed`, unless the run already has a failure, so `run`'s `Result` carries it. Both quad demos turn it on and exit nonzero.

## Unattended mode (`Config.unattended`)

An opt-in, low-level facility for automating real native applications from a background process. The default interactive path, nonactivating panels, `run_resident`, `run_retained` and text sessions are unchanged. The full design is `impl-plans/gekko-background/design.md`; checks are `mise run verify:unattended-window` (`tests/unattended_window`).

- **Configuration.** `unattended` is rejected with `Bad_Config`, before any backend selection or AppKit access, when combined with `activate`, `nonactivating`, `utility_panel`, `capture_drawable`, a non-default `appearance` or a caller backend; `run_retained` and `run_resident` refuse it. Ordinary validation still applies (a `Text_Client` still needs its installer). Input hooks may be set but are never called.
- **Process.** The application singleton is inspected first. A fresh process gets `sharedApplication` and a verified Accessory policy before any window exists; an existing inert Accessory singleton (inactive, not running, no key or visible window) is reused; anything else is rejected unchanged. The policy is never set to Regular, activation never happens and `NSApplication.run` is never called. The process stays Accessory after teardown. Choosing or reusing the singleton needs Accessory. An observation of the process during a session (`unattended_facts_inert`) accepts Accessory or Prohibited, which may not create windows or be activated and can be read for one sample under load (`docs/migration/gekko-inert-facts.md`).
- **Window.** A real `NSWindow` and paused `MTKView` are created and never ordered, fronted, made key or shown; there is no first responder, tracking area, event post, wake event, health timer or show-then-hide. `request_focus` is denied.
- **Loop.** `run` stays synchronous; the session owns a main-thread loop with a pool per turn. `request_display` only marks a request pending. Each turn consumes one eligible request (Live, dirty, not guarded, not nested, not waiting on a deferral) by calling `MTKView draw`, so the normal delegate, `window_frame_cycle`, `frame_attach`, commit and disposition ordering apply. Five monotonic seconds without a commit fail the run with `Stalled`; repeated requests cannot reset the deadline and a stall is never a clean close.
- **Presentation.** The view's own current drawable and pass are probed first and, when valid, presented normally. After three consecutive misses the session selects, once, an owned `BGRA8` device texture sized to the sampled drawable extent; that path omits `presentDrawable` and claims no display presentation (`unattended_target` reports the path). Format, extent, device and attachment identity are validated; frame errors never fall back. The target is held until the drain barrier and replaced only at zero GPU debt. Capture is not supported in this mode (`capture_drawable` is rejected); offscreen pixels are verified by independent GPU readback in the tests.
- **Teardown.** Unchanged ordering: stop freezes submissions, dispatch unwinds, input detaches, the blocking finished/submitted barrier runs, close is called once per entered init, then native close and reverse release. The unused timer slot is acquired as an explicit no-op. Repeat runs in one process are supported.
- **Service hook.** Optional `Hooks.unattended_service(w, user)`, honored only by the unattended loop of `window.run`; nil keeps the scheduling above and every other mode ignores it. At most once per loop turn, on the main thread at dispatch depth zero, outside draws and dispositions, while Live after a successful init (`unattended_service_eligible`). Pending work, dirty state, GPU debt and a waiting deferral do not inhibit it. Never delivered during startup, after stop, init failure, GPU failure (including a diagnostic being written) or stall expiry, never recursively, and never synchronously from `request_display`, `request_close` or a draw. It may poll `gpu_snapshot`, call `request_display` (which wakes a deferred frame) or `request_close`, then return promptly. A nested `run` inside it returns `Nested_Run`. After it returns, stop, failure and expiry outrank pending work, so at most one draw follows and none after a close. Polling and requests never renew the stall budget; only a growing submission count does.

## Close requests (`Hooks.close_request`)

An opt-in hook lets the host allow, refuse or defer a user close and an application quit. The decisions are platform independent (`window/close_request.odin`) and run unchanged on the fake backend; `window/close_darwin.odin` holds `windowShouldClose:`, the application delegate and the native effects. A deferred quit is cancelled and `terminate:` is sent again once every window allowed it, never `NSTerminateLater`. Only Live windows with the hook are registered; `window_stop` unregisters them, so teardown is never blocked. The full design is `docs/migration/gekko-window-primitives.md`; checks are `mise run verify:close-request` (`tests/close_request`).

## Visibility (`Hooks.visibility`)

`window/visibility.odin` decides what the host hears from one backend sample, taken on occlusion and geometry notifications and on the health tick; Covered needs two ticks in a row. It runs unchanged on the fake backend, `window/visibility_darwin.odin` holds the AppKit mapping, and the design is `docs/migration/gekko-draw-helpers.md` (checks: `mise run verify:draw-helpers`).

## Motion (`Hooks.frame_tick`, `Hooks.reduce_motion`, `current_visibility`)

`window/frame_clock.odin` and `window/reduce_motion.odin` decide, without Apple imports, when a native frame source exists and what the host hears; they run unchanged on the fake backend. `window/frame_clock_darwin.odin` holds the window's `CADisplayLink` (macOS 14) and `window/reduce_motion_darwin.odin` the setting and its workspace notification. The stop gate ends the clock before `quiesce`. The design is `docs/migration/gekko-motion.md` (checks: `mise run verify:motion`).

## Waker (`window.Waker`)

A host-owned owner beside `Service_Timer`, independent of any window session, for telling the main thread that work made elsewhere is ready, without polling from a repeating timer. `waker_start` (main thread) adds one version 0 source to the main run loop, in the default mode and with `common_modes` in the common modes, so a delivery happens in the same situations as a timer tick. `waker_signal` may be called from any thread between a successful start and the release. Signals are coalesced and none is lost: the signal exchanges an atomic word to pending, signals the source and wakes the loop, and the delivery exchanges the word to idle before it calls. A delivery never nests; a signal that meets a call on the stack stays pending and the source is signalled again after the call. `waker_release` invalidates and then releases the source, is `.Busy` from inside the call, and nothing is called after `.None`. The host stops its signalling threads, or takes the waker away from them, before it releases: a later signal is a use after free that Gekko cannot detect.

The unattended loop never runs the run loop and calls `Hooks.unattended_service` every turn, so a host on that route needs no waker. `waker_poll` delivers a pending signal for a host or loop that wants one without the run loop.

## Full screen

The native window owns full-screen state and the pending request across content
replacement. AppKit delegate calls update that state. The health timer sends
requests outside startup, draw, and input callbacks. The stop gate cancels a
pending request before native teardown. Side panes share the host window's
state and request path. See the [full-screen contract and model](../docs/migration/gekko-full-screen.md).
