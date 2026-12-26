# Window Session Review (`window/`)

## Verdict

**APPROVED** *(conditional on the coordinator's live `.raven/window-demo --smoke` run in a graphical session, which is prohibited in this review step by the no-launching-windows constraint).*

All three **Medium** findings and two of the three **Low** findings from the prior review pass have been fixed and independently verified. Every static check, all **62/62** windowless tests (including the previously uncompiled `window/corrective_test.odin` and `window/boundary_test.odin`), the demo build, linked-library audit, Quint syntax/simulation + Odin replay, exhaustive TLC state-space check, and Lean proof/axiom audit **passed** with zero warnings, zero memory leaks, and zero bad frees:

- `odin check window -no-entry-point -vet` — clean, exit `0`
- `odin test window -out:.raven/window-test` — **62/62 tests passed** (`6.895 ms`), 0 leaks, exit `0`
- `odin test window -vet -define:ODIN_TEST_THREADS=1 -out:.raven/window-test-vet -keep-executable` — **62/62 tests passed** (`43.207 ms`) under `-vet` on 1 thread, 0 leaks, exit `0`
- `odin build window/demo -vet -out:.raven/window-demo` — clean, exit `0` (unknown arg `--bogus` exits `2`; `otool -L` links exclusively macOS system libraries and frameworks)
- `odin build window/replay -out:.raven/window-replay` + `.raven/window-replay --negative` — clean, all 25 mutated columns rejected, 0 leaks, exit `0`
- `.raven/raven quint check window/lifecycle.qnt` — clean, exit `0`
- `RAVEN_RUNNER=window/replay .raven/raven quint test window/lifecycle.qnt safe 100 60 12345` — **100/100 traces replayed** (`647 ms`), 0 divergences, 0 leaks, exit `0`
- `.raven/raven lean prove window/Coordinates.lean` — **39 declarations, 33 theorems**, standard axioms only, exit `0`
- Exhaustive TLC verification of `window/lifecycle.qnt` (`--backend tlc --max-steps 4 --invariant safe`) — **7,711 distinct states** (`185,511` generated, depth 20, `0` left on queue), 0 violations (`3.138 s`), exit `0`
- `.raven/window-demo --smoke` — **not run** in this review turn (no launching windows); coordinator runs `.raven/window-demo --smoke` in a graphical session.

No High or Medium findings remain. Three **Low (non-blocking)** follow-up items carried over from prior Finding 6 are documented below for completeness.

---

## Resolution of Prior Review Findings

| Prior Finding | Severity | Status | Verified In |
| --- | --- | --- | --- |
| 1. Missing `w.stopped` rechecks in `ak_front` / `window_go_live` | Medium | **Resolved** | `window/backend.odin:343-363` (`ak_front` rechecks `w.stopped` after `makeKeyAndOrderFront`, `makeFirstResponder`, and `activate`, and returns `w.stopped` if `makeFirstResponder` returns `false`), `window/session.odin:138-144` (`!w.b.front(...) && !w.stopped`), `window/corrective_test.odin:12-39` (`close_requested_during_front_is_clean_not_a_front_failure`, `front_failure_without_close_still_fails`). |
| 2. `setContentView(nil)` skipped on native-close (`windowWillClose:`) teardown | Medium | **Resolved** | `window/backend.odin:227-244` (`ak_release(.View)` unconditionally calls `unbind_view(ns.view)`, `ns.window->setDelegate(nil)`, and `ns.window->setContentView(nil)` before releasing `view` and `window`), `window/backend.odin:266` (stale `ak_detach` comment corrected). |
| 3. Missing scoped `NS.AutoreleasePool` in 3 C trampolines, unchecked `ns.window`, pre-gate mutation in `focus_apply` | Medium | **Resolved** | `window/classes.odin:289-300` (`focus_apply` returns early when `!deliverable(w)`), `window/classes.odin:439-457` (`imp_become_first_responder` & `imp_resign_first_responder` guard `w.native_state.window != nil` and use scoped `NS.AutoreleasePool`), `window/backend.odin:401-410` (`ak_drawable_size_will_change` uses scoped `NS.AutoreleasePool`), `window/corrective_test.odin:59-72` (`focus_while_gated_neither_delivers_nor_latches`). Verified all production `proc "c"` trampolines across `window/`. |
| 4. Edge-case hardening in `ak_frame_begin`, `window_frame_cycle`, unused `Failure` variants | Low | **Resolved** | `window/backend.odin:452-454, 467-468` (`ns.window == nil` skip and `!finite(f64(ds.width)) || !finite(f64(ds.height))` stale check), `window/session.odin:442-446` (pre-draw `submitted == max(u32)` check), `window/corrective_test.odin:42-56` (`saturated_submission_counter_never_calls_the_draw_hook`). Unused `Failure.Class`/`Window`/`Tracking` variants intentionally retained for API compatibility (`window/implementation.md:70`). |
| 5. Unannotated `foreign objc_lib` block exporting 10 `libobjc` symbols | Low | **Resolved** | `window/appkit.odin:17` now marks the foreign block `@(private = "package", default_calling_convention = "c")`. |
| 6. Smoke isolation, per-axis scroll check, optional windowless edge-case tests, stale docs | Low | **Partially resolved (residual Low)** | `window/corrective_test.odin` added 4 passing tests (62 total). Remaining non-blocking items recorded in Actionable Findings below. |

---

## Independent Verification Evidence

All checks ran sequentially in the foreground from `/Users/taco/gits/tacogips/gekko` with Odin `dev-2026-12-nightly:709b1cf` and local `.raven/raven`. Complete stdout/stderr logs are preserved under `/Users/taco/gits/tacogips/gekko/.raven/window-logs/`.

| Check | Command | Exit | Complete Log Path | Result / Evidence |
| --- | --- | --- | --- | --- |
| Static check (`-vet`) | `odin check window -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-vet.log` | Clean (0 bytes output) |
| Windowless tests (default) | `odin test window -out:.raven/window-test` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-odin-test.log` | **62/62 passed** (`6.895 ms`, 10 threads), memory tracking clean (0 leaks) |
| Windowless tests (`-vet`, 1 thread) | `odin test window -vet -define:ODIN_TEST_THREADS=1 -out:.raven/window-test-vet -keep-executable` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-odin-test-vet.log` | **62/62 passed** (`43.207 ms`, 1 thread) under `-vet`, 0 leaks |
| Demo build (`-vet`) | `odin build window/demo -vet -out:.raven/window-demo` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-demo-build.log` | Clean (0 bytes output) |
| Demo unknown arg | `.raven/window-demo --bogus` | `2` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-demo-usage.log` | `gekko window demo: unknown argument: --bogus` (exits before AppKit) |
| Linked libraries | `otool -L .raven/window-demo .raven/window-test-vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-otool.log` | Exclusively macOS system libraries/frameworks (`libobjc.A.dylib`, `libSystem.B.dylib`, `AppKit`, `CoreFoundation`, `CoreGraphics`, `Foundation`, `Metal`, `MetalKit`, `QuartzCore`) |
| Replay build | `odin build window/replay -out:.raven/window-replay` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-replay-build.log` | Clean (0 bytes output) |
| Replay `--negative` | `.raven/window-replay --negative` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-replay-negative.log` | `negative test: every mutated column was rejected` (all 25 columns), 0 leaks |
| Quint syntax/type check | `.raven/raven quint check window/lifecycle.qnt` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-quint-check.log` | Clean (0 bytes output) |
| Quint simulation + replay | `RAVEN_RUNNER=window/replay .raven/raven quint test window/lifecycle.qnt safe 100 60 12345` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-quint-test.log` | `ITF directory .raven/traces.7664225673 (seed 12345)`, `[ok] No violation found (647ms at 155 traces/second)`, `Replayed 100 traces`, 0 memory errors |
| Lean proof & axiom audit | `.raven/raven lean prove window/Coordinates.lean` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-lean-prove.log` | `axiom audit ok: window/Coordinates.lean (39 declarations, 33 theorems, only propext/Classical.choice/Quot.sound)` |
| TLC model check | `(cd .raven/window-tlc && "$root/.raven/raven" quint verify "$root/window/lifecycle.qnt" --backend tlc --max-steps 4 --invariant safe)` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/window-logs/review2-tlc.log` | Exhaustive BFS completed: `185511 states generated, 7711 distinct states found, 0 states left on queue`, depth 20, `[ok] No violation found (3138ms)` |
| Live `--smoke` | `.raven/window-demo --smoke` | not run | none | Not executed in review (no launching windows); coordinator runs in a graphical session |

---

## Actionable Findings (Low, Non-Blocking)

### 1. [Low] Smoke-mode input isolation and per-axis scroll check

- **Locations:** `window/demo/main.odin:169-205` (`h_pointer`, `h_scroll`), `window/synthetic.odin:95` (`send_synthetic_scroll`).
- **Issue:**
  - During `--smoke`, `h_pointer` checks `win.synthetic_event(w) != nil` only when appending to `d.events`, so an accidental real pointer event on the window during an attended run could still mutate `d.card`, `d.dragging`, `d.hover`, and `d.input_rev`. `h_scroll` does not check `win.synthetic_event(w) != nil`.
  - `send_synthetic_scroll` rejects `(native.dx == 0 && native.dy == 0)` rather than checking each requested nonzero axis (`(vertical != 0 && native.dy == 0) || (horizontal != 0 && native.dx == 0)`), which would catch a single dropped axis.
- **Action (optional follow-up):** Guard `if d.smoke && win.synthetic_event(w) == nil { return }` in `h_pointer` and `h_scroll`, and tighten the per-axis nonzero check in `send_synthetic_scroll`.

### 2. [Low] Optional windowless edge-case test coverage gaps

- **Locations:** `window/window_test.odin:1022-1045, 1249-1285`, `window/session.odin:385-388, 403-431`.
- **Issue:** As already logged in `window/tests.md:79`, three edge paths lack dedicated windowless tests:
  - Calling `request_display(w)` inside `p_pointer` (`pointer_events_reach_the_host_and_requests_defer_inside_dispatch`) to exercise `dispatch_end` deferral outside draw.
  - Exhausting `MAX_RESAMPLES` when `hooks.resize` keeps mutating geometry, and nested `window_frame_cycle` refusal (`if w.in_draw`).
  - Dispatching ObjC responder selectors (`mouseDown:`, `scrollWheel:`, `keyDown:`, `keyUp:`, `flagsChanged:`, `becomeFirstResponder`, `resignFirstResponder`) directly onto a detached `GekkoWindowView*` instance to exercise inert IMP execution end-to-end.
- **Action (optional follow-up):** Add targeted windowless tests for these three edge paths in `window/window_test.odin`.

### 3. [Low] Reconcile `window/tests.md` and `window/implementation.md` after coordinator smoke run

- **Locations:** `window/tests.md:5-23, 77`, `window/implementation.md:7-11, 15-29`.
- **Issue:** `window/tests.md` still shows `"Status: nothing was executed"` and `"not run"` for every check (because the test worker lacked shell approval) and lists 62 tests as unconfirmed. `window/implementation.md` still cites `44 passing windowless tests` in its Verification section and omits `boundary_test.odin` and `corrective_test.odin` from its Files table.
- **Action:** Update `window/tests.md` and `window/implementation.md` with the verified 62-test results, logs, and the coordinator's live `--smoke` log/exit status.

---

## Summary of Audited Contract Areas

| Area | Status | Notes |
| --- | --- | --- |
| Public API, dependencies & demo separation (`types.odin`, `appkit.odin`, `demo/main.odin`) | **Pass** | Zero app-specific deps (`../metal` + macOS toolchain bindings only); `otool -L` links system libraries/frameworks only; `foreign objc_lib` is package-private; `window` owns no editor data; atomic nested-run guard and sequential runs supported; demo rejects unknown args with exit `2` and uses a joined cancellable watchdog with no AppKit access. |
| AppKit lifecycle & teardown (`session.odin`, `backend.odin`) | **Pass** | Ordered 5-slot acquire and reverse-order release; single irreversible stop gate; `ak_front` rechecks `w.stopped` after each reentrant native call; `ak_release(.View)` disconnects delegate and `contentView` on both programmatic and native-close paths; `NS.Block_createLocalWithParam` + nil check + balanced `release()`; `setReleasedWhenClosed(false)`; retained health timer invalidated before block release; `OdinViewDelegate` embedded at stable address and detached after unwind; prepared benign `ApplicationDefined` wake event posted once for entered loops. |
| Class registration & IME compatibility (`classes.odin`) | **Pass** | Audited against `ime/design.md` and `ime/appkit.odin`: `gekko_window` vs `gekko_ime_session` ivars do not collide; zero selector overlap across all 11 window selectors and 14 IME selectors; `.Text_Client` omits `keyDown:` and `acceptsFirstResponder`, runs `installer(cls)` before registration, verifies both local overrides + `NSTextInputClient`, disposes unregistered pair on any failure, caches by `(mode, installer)`, never reuses unrelated classes; `hooks.close` runs with view/renderer live so `ime.detach` succeeds cleanly; every production `proc "c"` trampoline restores Odin context and uses a scoped `NS.AutoreleasePool`. |
| GPU completion & frame transaction (`frame.odin`, `session.odin`, `backend.odin`) | **Pass** | Nonwrapping `counter_inc` pre-checked before `call_draw` and incremented before `cmd->commit()`; `gpu_completed` touches only fixed-address `Gpu_Stats` with release/acquire barriers and scoped pool; `finished` incremented last; drain barrier waits for `finished == submitted` before releasing renderer/block, with sticky 5 s timeout retaining resources; `ak_frame_begin` guards `ns.window == nil` and non-finite `drawableSize`; `NotEnqueued` checked before and after host draw. |
| Input, coordinates, focus & metrics (`input.odin`, `classes.odin`, `backend.odin`) | **Pass** | Top-left flip `(u - a, H - (v - b))` and inverse `(a + x, b + (H - y))` never multiply by backing scale; outside drags unclamped; scroll preserves signed `dx`/`dy`, precision, phases; `isARepeat` read only on `.Down`, `clickCount` only on `.Down`/`.Up`; unhandled keys forwarded once to `nextResponder`; tracking area covers hover/enter/exit (`ActiveAlways`, `InVisibleRect`); `focus_apply` gates on `deliverable(w)` before `focus_update`; metrics published before resize and reconciled against actual texture pixels. |
| Formal Quint model & Odin replay (`lifecycle.qnt`, `replay/main.odin`) | **Pass** | Exhaustive TLC BFS verified all `7,711` distinct states (depth 20, `0` violations); 100/100 seeded traces (`seed 12345`) replayed against real production `session.odin` procedures comparing all 27 columns; `--negative` rejects all 25 mutated columns with 0 leaks. |
| Lean coordinate proofs (`Coordinates.lean`) | **Pass** | 39 declarations, 33 theorems, zero `sorry`, standard axioms only (`propext`, `Classical.choice`, `Quot.sound`); proves both compositions, translation invariance, horizontal/vertical displacement, exact half-open equivalence, top-left inclusion, right/bottom exclusion, and componentwise integer scaling without backing scale. |
| Test suite (`window_test.odin`, `boundary_test.odin`, `corrective_test.odin`, `tests.md`) | **Pass** | **62/62** windowless tests (44 contract + 14 boundary/differential + 4 corrective) pass under both default and `-vet` single-threaded runners with 0 leaks. Coordinator still needs to run live `.raven/window-demo --smoke` in a graphical session and update `tests.md`/`implementation.md`. |
