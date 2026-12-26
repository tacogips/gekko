# Independent verification review: host-deferred window frames (`window.defer_frame`)

Target: Gekko `window/` package on baseline `1aec62e`, Odin `dev-2026-12-nightly:709b1cf`, macOS AppKit + Metal.

## Verdict

**PASS** — Implementation, formal Quint proof, Odin replay runner, and windowless acceptance suite are independently verified with zero production defects found. Ready for coordinator hardware smoke (`mise run smoke:window`) and Emaki adoption.

## Independent code and contract audit

### 1. Public API and compatibility (`window/appkit.odin`, `window/types.odin`)
- `window.defer_frame(w: ^Window) -> bool` is exported alongside `request_display` with explicit contract documentation covering main-thread affinity, draw-hook scope, pre-encoding/pre-attachment ordering, single abandon, dirty retention, host-owned wakeup, and invalid-context rejection.
- `Hooks`, `Config`, `Frame`, `Backend`, `Native`, `Result`, `Failure`, `Reason`, `Metrics`, `Pointer`, `Scroll`, `Key`, `Gpu_Snapshot`, `Phase`, `Slot`, and `Frame_Decision` are unchanged; `window/demo` builds cleanly with `-vet` without modification.
- Only `draw_depth: int` and `frame_deferral: Frame_Deferral` (`enum u8`) are added inline to `Window` (zero-initialized in `window_begin`, cleared in `window_cleanup`). No per-frame heap allocation, GPU wait, sleep, or extra timer is introduced.

### 2. Lifecycle state machine and reentrancy (`window/session.odin`, `window/backend.odin`, `window/classes.odin`)
- **Strict draw-hook scope**: `window_frame_cycle` sets `w.draw_depth = w.depth` immediately before `call_draw` and resets `w.draw_depth = 0` immediately on return. `window_defer_frame` checks `w != nil && deliverable(w) && w.in_draw && w.draw_depth > 0 && w.depth == w.draw_depth`, rejecting `nil`, inactive/stopped phases, outside-draw calls (including while `Live` and `Waiting`), `init`, `close`, `resize` during resampling (`in_draw == true`, `draw_depth == 0`), and nested input/focus callbacks inside draw (`depth > draw_depth`), while allowing real draws nested inside another dispatch (`depth == draw_depth > 1`).
- **Resolution precedence**: `requested := w.frame_deferral == .Requested` is captured and cleared to `.None` immediately after `call_draw`. Post-hook branches execute in exact order:
  1. `!ok` -> single `frame_abandon`, `window_fail(w, .Draw_Rejected, ...)`, return `.Failed` (preserves first stop reason and fatal rejection even if `defer_frame` was called).
  2. `w.stopped` -> single `frame_abandon`, return `.Abandoned` (stop takes precedence over deferral).
  3. `requested` -> sets `w.dirty = true`, clears `w.deferred_display = false`, sets `w.frame_deferral = .Waiting`, calls `frame_abandon` once, returns `.Skipped` without calling `frame_attach`, `counter_inc(&w.gpu.submitted)`, `frame_commit`, or `display`.
  4. Otherwise -> unchanged attach, stop recheck, checked submission increment, and commit path.
- **No busy loop and host-owned wakeup**:
  - `dirty_draw_eligible(w)` gates both `window_frame_cycle` and `window_health_tick` (`ak_health_tick`).
  - While `Waiting`, unsolicited view draws return `.Idle` before `frame_begin` (never acquiring a drawable or command buffer), and `window_health_tick` resets `retry_ticks = 0` without calling `display`, while continuing to invoke `window_poll(w)` so async GPU errors still stop the session.
  - Ordinary backend `Frame_Decision.Skip` leaves `frame_deferral == .None` and preserves bounded `RETRY_TICKS` retries.
  - Same-cycle invalidations (`request_display`, `window_geometry_changed`, or nested `window_frame_cycle` during draw) fold into `dirty` and drop `deferred_display` on entry to `Waiting`, preventing immediate rescheduling by `dispatch_end`.
  - The next deliverable `request_display(w)` (direct, via nested input dispatch, via `focus_apply`, or via `window_geometry_changed`) clears `Waiting -> .None` even when already `dirty` and resumes ordinary coalescing.
- **AppKit/Metal resource lifetime**: In `ak_draw_in_view`, the autoreleased `MTLRenderPassDescriptor`, `CAMetalDrawable`, and unsubmitted `MTLCommandBuffer` are dropped by `ak_frame_abandon` (`ns.cmd = nil`, `ns.drawable = nil`) and released when `ak_draw_in_view`'s scoped `NS.AutoreleasePool` drains, with no `presentDrawable`, `addCompletedHandler`, or `commit`.

### 3. Formal proof and Odin replay (`window/lifecycle.qnt`, `window/replay/main.odin`, `window/check-deferral.sh`)
- `lifecycle.qnt` models `waiting` (`0`/`1`), shares `canDraw(s) = live(s) and s.dirty == 1 and s.waiting == 0` across `skip` and all draw actions (including the `draw_ok` submission bound `canDraw(cur) implies sub < 2`), adds `doDrawDefer` (`op = "draw_defer"`, `fx = 2052` when eligible, `0` otherwise), preserves `waiting` across `finish`/`poll`/stop/unwind/drain, clears `waiting` on live `invalidate` and `cleanup`, and enforces no phantom submission and no display/commit on `draw_defer` in `safe`.
- `replay/main.odin` drives the real session procedures on `Fake`, calls public `win.defer_frame(w)` from `h_draw`, computes eligibility from observed pre-state (never trace columns), asserts exact `Frame_Begin`, `Frame_Abandon`, `Frame_Attach`, and `Frame_Commit` deltas, compares `waiting` on every row, rejects any leaked `.Requested` or nonzero `draw_depth`, and tests `waiting` in `--negative`.
- Independent inspection of `.raven/traces.8211841077` (100 random traces, seed `12345`) confirmed `0/100` random traces reach `Live`, validating why `window/check-deferral.sh` explicitly generates and replays the two Quint witness runs (`deferRetryTest`, 24 states; `deferCloseDrainTest`, 17 states) plus `--negative` on every `mise run test:window`.

### 4. Additional edge-case coverage added during verification (`window/backpressure_test.odin`)
No defects were found in the production code, Quint spec, or replay runner. To tighten acceptance coverage on edge interactions, the following cases were added to `window/backpressure_test.odin` (70 -> 72 window tests):
- Rejecting `defer_frame(&w)` outside draw while `Live` and `Waiting` without mutating `Waiting`.
- Combining `defer_frame(&w)` -> `request_close(&w)` -> `return false` (`Failure.Draw_Rejected`, preserving `Reason.Requested`, single abandon).
- Waking `Waiting` from nested input dispatch (`pointer` calling `request_display` coalescing to 1 `Display` on `dispatch_end`), waking via `focus_apply`, and ensuring `request_display` before a nested deferring draw does not schedule a spurious `Display` on outer `dispatch_end`.
- End-to-end `run_session` lifecycle test (`Fake.loop_script`) exercising defer, idle unsolicited draw, health ticks, completion-timer wake and submit, second defer with frame 1 in flight, close while `Waiting`, and zero-phantom drain through `window_drain_blocking`.

## Verification evidence

All commands ran sequentially in the foreground to terminal exit after the final edit:

| Check | Command | Exit | Complete log / artifacts |
| --- | --- | --- | --- |
| Full window verification suite (72 tests with `-vet` and memory tracking, demo `-vet` build, Lean proof, Quint typecheck, `window/check-deferral.sh` witness replay + `--negative`, 100-trace random replay seed `12345`) | `mise run test:window` | `0` | `.raven/backpressure-verify-test-window.log`, `.raven/traces.8211841077` |
| Targeted Quint witness generation, direct `window/replay` execution, `--negative` column mutation check, `raven quint replay`, and 500-sample randomized `safe` check (seed `54321`, 80 steps) | `quint test window/lifecycle.qnt ...`, `odin build window/replay -out:.raven/backpressure-verify-replay`, `.raven/backpressure-verify-replay ...`, `.raven/backpressure-verify-replay --negative`, `RAVEN_RUNNER=window/replay .raven/raven quint replay ...`, `quint run window/lifecycle.qnt --backend typescript --invariant safe --max-samples 500 --max-steps 80 --seed 54321 --verbosity 1` | `0` | `.raven/backpressure-verify-replay.log`, `.raven/backpressure-verify-trace-deferRetryTest.itf.json`, `.raven/backpressure-verify-trace-deferCloseDrainTest.itf.json` |

### Summary of verified outputs
- `odin test window -vet -out:.raven/window-test`: `Finished 72 tests in 10.777ms. All tests were successful.` (zero memory leaks, zero per-frame allocations verified by `mem.Tracking_Allocator`).
- `odin build window/demo -vet -out:.raven/window-demo`: exited `0`.
- `.raven/raven lean prove window/Coordinates.lean`: `axiom audit ok: window/Coordinates.lean (39 declarations, 33 theorems, only propext/Classical.choice/Quot.sound)`.
- `.raven/raven quint check window/lifecycle.qnt`: exited `0`.
- `sh window/check-deferral.sh`: `deferRetryTest` and `deferCloseDrainTest` passed (`2 passing`), `Replayed 2 traces`, `--negative` passed.
- `python scripts/quint-test.py window/replay window/lifecycle.qnt safe 100 60 12345`: `[ok] No violation found`, `Replayed 100 traces`.
- Independent 500-sample randomized `quint run` (seed `54321`, 80 steps): `[ok] No violation found`.
- Independent `.raven/backpressure-verify-replay --negative`: rejected every mutated column including `waiting`.

## Scope and handoff check
- Verification edits remained strictly inside `window/` (`window/backpressure_test.odin`, `window/backpressure-review.md`).
- No git writes, no visible windows opened, no downloads; all binaries, traces, and logs remain under `.raven/`.
- Unchecked by design (coordinator-owned): hardware smoke (`mise run smoke:window`) and Emaki draw-hook adoption.
