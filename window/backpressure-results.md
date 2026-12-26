# Host-deferred window frames — implementation and verification results

Target: Gekko `window/` package on baseline `1aec62e`, Odin `dev-2026-12`, macOS AppKit + Metal.

## Problem verified

Previously, returning `false` from `Hooks.draw` unconditionally failed the window session with `Failure.Draw_Rejected` (`window/session.odin`). Because no transient host-skip API existed, an editor hitting GPU completion-slot backpressure had to block the main thread (up to 100 ms) waiting for a slot instead of yielding immediately, and could not transiently defer a stale drawable resize without fatally stopping the session.

## API and host contract

Added `window.defer_frame(w: ^Window) -> bool` alongside `request_display` in `window/appkit.odin`. `Hooks`, `Config`, `Frame`, `Backend`, and all existing callers remain unchanged.

- **Allowed scope**: main thread only, inside the current window's active `Hooks.draw` callback, before reserving completion-dependent resources, attaching any completion handler, creating an encoder, or encoding GPU work.
- **Accepted call**: returns `true` (including repeated calls during the same draw). Returning `true` from `Hooks.draw` then abandons the acquired frame via `frame_abandon` exactly once, returns `Frame_Outcome.Skipped`, retains `dirty = true`, enters `Frame_Deferral.Waiting`, and never attaches, presents, commits, or increments `gpu.submitted` / candidate `frame.sequence`.
- **No busy loop / host-owned wakeup**: deferring never calls `display` and clears any same-cycle `deferred_display` bit on entry to `Waiting` so `dispatch_end` cannot reschedule immediately. While `Waiting`, unsolicited view draws return `Frame_Outcome.Idle` before frame acquisition, and `window_health_tick` / `ak_health_tick` resets `retry_ticks` without scheduling display retries while continuing to call `window_poll` so asynchronous GPU errors still stop the session. Ordinary backend `Frame_Decision.Skip` keeps its existing bounded health-timer retry behavior.
- **Resuming**: the next deliverable `request_display(w)` (including `window_geometry_changed` and focus invalidation) clears `Waiting` even when `dirty` is already set, then uses ordinary dispatch coalescing. GPU completion (`finish`) alone never clears `Waiting`.
- **Rejections & precedence**: `defer_frame` rejects `nil`, inactive, stopped, and wrong-callback calls (`init`, `resize` including resampling inside `window_frame_cycle`, top-level or nested `pointer`/`scroll`/`key`/`focus`, `close`, and outside any callback) with `false` and no mutation. Inside `draw`, a `false` return still fails with `Failure.Draw_Rejected` even if `defer_frame` was called; `request_close` / stop takes precedence over deferral and returns `Frame_Outcome.Abandoned` with one abandon and single stop/wake.
- **No per-frame heap, GPU wait, or sleep**: deferral adds only `draw_depth: int` and `frame_deferral: Frame_Deferral` (`enum u8`) directly in `Window`. Verified at zero allocations (`total_allocation_count == 0`, `total_memory_allocated == 0`) with `mem.Tracking_Allocator`.

## Files changed (strictly under `window/`)

- `window/types.odin`: added `Frame_Deferral` (`None`, `Requested`, `Waiting`) and `Window.draw_depth` / `Window.frame_deferral` (kept separate from `deferred_display`).
- `window/appkit.odin`: exported `window.defer_frame(w: ^Window) -> bool` with explicit contract documentation.
- `window/session.odin`: added `dirty_draw_eligible`, `window_defer_frame`, and `window_health_tick`; updated `window_request_display`, `window_frame_cycle`, and `window_cleanup`.
- `window/backend.odin`: wired `ak_health_tick` to `window_health_tick`.
- `window/lifecycle.qnt`: modeled `waiting` (0/1), shared `canDraw` guard across `skip` and all draw actions (including the `draw_ok` submission bound), added `doDrawDefer` (`draw_defer`), extended `safe` invariants (no phantom submissions, `waiting == 1 implies dirty == 1`, `draw_defer` never changes `sub`/`fin`/`phase`/`failedFlag` or emits commit/display), and added targeted witness runs `deferRetryTest` and `deferCloseDrainTest`.
- `window/replay/main.odin`: registered `draw_defer`, reset probe switches in `begin_step`, invoked public `win.defer_frame(w)` from `h_draw`, verified eligibility from observed pre-state plus exact begin/abandon/attach/commit deltas, compared `waiting` on every row, checked no leaked transient deferral state, and added `waiting` to `--negative`.
- `window/backpressure_test.odin`: added 8 windowless fake-backend acceptance tests covering multi-defer retries and candidate sequences `1, 1, 1`, zero per-frame heap allocations, outstanding-work completion blocking and health-tick retry gating, GPU error polling and close/drain without phantom work, invalid-context rejections, repeat/reentrant/nested-entry coalescing, changed-metrics resampling, and false/close precedence.

## Verification evidence

All commands ran in the foreground to terminal exit after the final source edits:

| Check | Command | Exit | Complete log / artifacts |
| --- | --- | --- | --- |
| Full window suite (70 tests with `-vet`, demo build, Lean proof, Quint check, 100-trace replay seed `12345`) | `mise run test:window` | `0` | `.raven/backpressure-test-window.log` |
| Targeted Quint deferral witness generation, real Odin replay, negative column test, and `raven quint replay` | `quint test window/lifecycle.qnt --backend typescript --out-itf '.raven/backpressure-trace-{test}.itf.json'`, `odin build window/replay -out:.raven/window-replay`, `.raven/window-replay ...`, `.raven/window-replay --negative`, `RAVEN_RUNNER=window/replay .raven/raven quint replay ...` | `0` | `.raven/backpressure-targeted-replay.log`, `.raven/backpressure-trace-deferRetryTest.itf.json`, `.raven/backpressure-trace-deferCloseDrainTest.itf.json` |

### Key verified results

- **Unit & acceptance tests**: `70/70` passed in `18.229ms` (`62` baseline + `8` new backpressure tests) with `-vet` and memory tracking enabled; zero leaked allocations, zero per-frame allocations on defer/retry.
- **Demo build**: `odin build window/demo -vet -out:.raven/window-demo` succeeded unchanged.
- **Lean proof**: `axiom audit ok: window/Coordinates.lean (39 declarations, 33 theorems, only propext/Classical.choice/Quot.sound)`.
- **Quint & replay**:
  - `.raven/raven quint check window/lifecycle.qnt` exited `0`.
  - `RAVEN_RUNNER=window/replay .raven/raven quint test window/lifecycle.qnt safe 100 60 12345` exited `0` (`Replayed 100 traces`).
  - Random 60-step traces with seed `12345` rarely survive all 5 acquisitions + `init_ok` without a stop (`0/100` reached `Live`), so the targeted Quint runs `deferRetryTest` (24 states) and `deferCloseDrainTest` (17 states) were generated directly by Quint and replayed through the exact same `window/replay` runner (`Replayed 2 traces`, exit `0`).
  - `deferRetryTest` explicitly exercises `Live & dirty -> draw_defer (waiting=1, sub=0, fx=2052) -> blocked draw_ok/skip/draw_defer (fx=0) -> invalidate (waiting=0, fx=32) -> draw_ok (sub=1, fx=2116) -> invalidate -> draw_defer -> finish (stays waiting=1) -> blocked draw_ok (fx=0) -> invalidate -> draw_ok (sub=2) -> finish -> close -> unwind -> cleanup`.
  - `deferCloseDrainTest` explicitly exercises closing and draining while `Waiting` with one earlier submission in flight and confirms zero phantom submissions.
  - `.raven/window-replay --negative` rejected every single mutated column, including `waiting`.

## Coordinator handoff

- No visible windows were opened and no git writes were performed.
- Coordinator can run native hardware smoke (`mise run smoke:window`) and adopt `window.defer_frame(w)` in Emaki's draw callback before attaching completions or encoding GPU work.
