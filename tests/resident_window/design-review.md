# Resident Window Lifecycle Design Review

## Verdict

**Approved (`approved: true`) — ready for implementation.**

The revised [design.md](file:///Users/taco/gits/tacogips/gekko/.raven/resident-window-tree.q7UEFTOB/tests/resident_window/design.md) resolves all five blocking findings from the initial review and incorporates the prior non-blocking notes cleanly. Independent re-verification against `window/`, `status_item/`, `scene_paint/`, `metal/`, `vendor/raven/`, `mise.toml`, `.agents/skills/odin-package-design/`, and the pinned Odin `dev-2026-12` / Lean `4.36.0` / Quint `0.35.0` toolchain found **no remaining blocking issues**.

---

## Resolution of Prior Blocking Findings

### F1. `Starting -> Stopping -> Draining` on early startup stop with outstanding GPU work — **Resolved**
* Lines 60, 76, 149, and 166 explicitly separate `Starting` dispatch enablement inside `window_go_live` from resident `Live`, require polling and checking `w.phase == .Live && !w.stopped` after `window_enter_init` (catching stops inside `window_request_display` despite `window_go_live` returning `true`), and route every stopped startup with outstanding GPU work through `window_unwind_begin` and `Draining` before `window_cleanup` and `Ended` without ever publishing `Live`.
* Verified against `window/session.odin:105-157` and `window/session.odin:539-600`.

### F2. Transition rules for `Ended` replies, `max(u64)` exhaustion, and `Config.backend != nil` — **Resolved**
* Lines 39, 47, 56–58, 65–66, 149, and 167 remove all transition ambiguity:
  * `Ended + Wait/Open/Close` ignores the payload, borrows nothing, preserves `attempt` (including `max(u64)`), and returns to `Idle`; `Ended + Quit` returns that `Ended` event's `Result` (and every reply during terminal shutdown has the same outcome).
  * `Idle(max(u64)) + Open` exits with driver failure `Result{failure = .Bad_Config, reason = .None}` without incrementing, wrapping, borrowing, starting, or emitting `Ended`; `Wait`, `Close`, and `Quit` remain valid at `max(u64)`.
  * `Idle + Open` below `max(u64)` with `req.config.backend != nil` increments `attempt` and refuses before `window_begin` with `Ended(attempt, Result{failure = .Bad_Config, reason = .None})`, remaining retryable from `Idle`.
* Representing `u64` serials as two checked unsigned 32-bit limbs on the ITF wire cleanly avoids `i64` overflow in both Quint's Rust backend and `vendor/raven/quint-odin` (`q.integer`).

### F3. Teardown order, stale-source hardening, and `updateWindows` boundary — **Resolved**
* Line 78 places `ns.window->orderOut(nil)` **after** `ak_detach(b, w)` inside the resident backend's `detach` override (guarded by `.View in w.acquired && !w.native_closed && ns.window != nil`), preventing synchronous AppKit delegate/tracking callbacks during teardown.
* Line 84 adds concrete stale-source guards to `window/classes.odin` (`delegate_window` requiring non-nil ivar, `w.native_state.bound`, and `rawptr(w.native_state.window_delegate) == self`; `imp_will_close`, `imp_did_become_key`, `imp_did_resign_key`, and `imp_geometry` requiring non-nil `note` and `rawptr(note->object()) == rawptr(w.native_state.window)`) and `window/backend.odin` (`ak_health_tick` requiring valid backlink, `bound`, and `timer != nil && w.native_state.timer == timer`). Verified no existing `window/` tests rely on bypassing these native guards.
* Line 77 pins the owner-side `updateWindows` call behind a private backend update hook invoked at most once per `Live` turn returning `Wait`/`Open` after post-turn reconciliation when still `deliverable(w)` and not quitting, followed immediately by `window_poll` and a stop recheck.

### F4. External Quint replay placement and zero production test hooks — **Resolved**
* Lines 153–157 move the standalone importing replay runner to `tests/resident_window/replay` with `#+test` sources, retain the binary via `odin test ... -keep-executable ... -- -help`, pass ITF paths on `argv` via a replay-only `@(init)` argument capture, and keep `test:window` independent of `vendor/raven/quint-odin`.
* The minimal replay adapter in `window/` lives in a `#+test` file guarded by `@(private) WINDOW_RESIDENT_TEST_HOOKS :: #config(WINDOW_RESIDENT_TEST_HOOKS, false)`, matching `scene_paint/hooks.odin` and keeping `deps.py --forbid-tests-under .` and `tests/imports` clean.
* Independently tested with the pinned Odin `dev-2026-12` compiler in an isolated scratch directory: confirmed `odin test` compiles `#+test` files in imported packages when enabled with `-define`, excludes gated exports without `-define` in both `odin build` and `odin test`, preserves `-help` exit code `0` under `-keep-executable`, runs the retained binary with positional `argv` paths under `ODIN_TEST_INLINE=true`, and emits `-export-dependencies:json` cleanly.

### F5. Lean 3-way correspondence pipeline, native deallocation witness targets, and isolated negative controls — **Resolved**
* Lines 147 and 159 specify pure `tests/resident_window/Contract.lean` + `tests/resident_window/Eval.lean` IO driver, `RAVEN_LEAN_SRC=tests/resident_window`, fresh run-scoped `RAVEN_LEAN_OLEAN` under `.raven`, cleared inherited `LEAN_PATH` for Raven, explicit `"$(mise where github:leanprover/lean4)/bin/lean" --run`, and pairwise 3-way row comparison across Lean, Quint, and Odin. Verified `RAVEN_LEAN_SRC=tests/resident_window` matches `vendor/raven/cli/lean.odin:252-264`.
* Line 186 specifies all five native deallocation witness targets (`NSWindow`, `MTKView`, `GekkoWindowDelegate`, `OdinMTKViewDelegate`, and `NSMenu` via `NSMenuDidAddItemNotification`) across accepted, `Init_Rejected`, and idle-quit scenarios with `deallocated == attached > 0` after bounded final pump and pool drains. Verified `MetalKit_extras.odin` (`View_setOdinDelegate`) and `scene_paint/host.odin:55-61` confirm all four window/view/delegate instances are live during `on_init` on both accepted and rejected attempts.
* Line 188 specifies the self-contained `.raven/<run>/controls/<case>/` staging layout (`window/`, `metal/`, `tests/resident_window/replay/`, plus read-only link to `vendor/raven/quint-odin`) and canonical `-export-dependencies:json` verification proving staged `window/resident.odin` and `metal` are compiled with checkout `window/` excluded. Verified `metal/` has no local package imports outside toolchain packages.

---

## Independent Verification Summary

Verified against the current checkout and pinned toolchain:
* **Public API & caller recipe:** Named `Resident_Phase` and `Resident_Action` enums, minimal `run_resident` signature with no AppKit/Metal exposure; caller recipe matches `scene_paint` (`Painter`, `Host`, `hooks()`, `init`, `draw`, idempotent `destroy`), `window.current_metrics(w)` (no `Frame` internals touched), and `status_item` (`begin_accessory`, `attach`, `update`, `pump_once`, `dispatch_one`, `take_overflow`, `detach` with zero required `status_item/` edits).
* **SDK selectors & bindings (`odin dev-2026-12`):** Confirmed `AK.App` (`NSApp`), `AK.ApplicationActivationPolicy.Accessory`, `AK.Application` (`activationPolicy`, `isRunning`, `updateWindows`, `windows`), `AK.Window` (`orderOut`, `performClose`, `isVisible`, `delegate`), `AK.Menu` (`performActionForItemAtIndex`), `AK.MenuDidAddItemNotification`, `NS.Notification->object()`, and `MTK.View->delegate()` / `MTK.View_setOdinDelegate`.
* **Odin `#+test` + `-keep-executable` + `@(init)` probe:** Verified directly on pinned Odin `dev-2026-12` in a cleaned temporary run directory under `scripts/odin_paths.py`.
* **Package boundaries & Raven CLI:** Verified `mise.toml`, `.agents/skills/odin-package-design/scripts/deps.py`, `tests/imports/imports_test.odin`, `vendor/raven/cli/lean.odin`, `vendor/raven/cli/quint.odin`, and `vendor/raven/quint-odin/{itf,driver}.odin`.

---

## Non-Blocking Implementation Notes

1. **`@(init)` calling convention in `tests/resident_window/replay`:** Pinned Odin `dev-2026-12` requires `@(init)` procedures to be `proc "contextless" ()`. Capture `os.args[1:]` and slice `os.args = os.args[:1]` only when `!(len(os.args) == 2 && os.args[1] == "-help")` so the build-time `-- -help` invocation succeeds while any unknown flags passed to the retained binary reach the replay test and fail explicitly.
2. **Delegate notification pool & timer guard split:** In `window/classes.odin`, check `note == nil` before creating the autorelease pool and validate `rawptr(note->object()) == rawptr(w.native_state.window)` inside the pool before mutating session state. Keep the native timer identity check in `ak_health_tick` (`window/backend.odin`) rather than `window_health_tick` (`window/session.odin`) so existing windowless tests stay unaffected.
3. **Distinct witness ObjC class and key in `tests/resident_window/consumer`:** Register the consumer's test witness class under a unique name (distinct from `GekkoStatusItemWitness` in `status_item/native.odin`) and use its own static key address so it cannot collide with `status_item` or `MetalKit_extras.odin`.
4. **Defensive startup stop:** Mirror `window/session.odin:645-647` after `window_enter_init` so any unexpected exit that is neither `Live` nor already `stopped` still calls `window_stop(w, .Failure)` before unwinding.
