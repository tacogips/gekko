# UI Slice Review

## Verdict

**PASS.**

All five follow-up items from the prior review have been implemented and independently verified in the foreground against the current working tree. Every required check passes:

- `odin check ui -no-entry-point -vet` — clean (exit 0)
- `odin test ui -out:.raven/ui-test` — **40/40 tests passed** with memory tracking enabled, 0 leaks, 0 bad frees (exit 0)
- `odin build ui/replay` + positive and negative ITF trace replays — positive trace passes (exit 0), deliberately wrong winner fails at step 1 with `field hit: expected 1, actual 2` (exit 1)
- `.raven/raven quint check ui/scene.qnt` + randomized differential replays (seed `12345`, 100 traces × 60 steps; seed `42`, 50 traces × 40 steps) — all pass (exit 0)
- `mise exec -- .raven/raven lean prove ui/Geometry.lean` — 37 declarations, 34 theorems, standard axioms only (exit 0)
- `mise run test:ui` — full gate passed in 16.78s (exit 0)

No blocking issues remain. Three minor informational hardening notes are recorded below.

---

## Scope and Files Reviewed

| File | Lines | Role | Imports / Dependencies |
| --- | --- | --- | --- |
| `ui/geometry.odin` | 166 | `Rect`, `Bounds`, `Clip`, `Hit_Mode`, closed/half-open containment, overflow handling, NaN/span-guarded `clip_intersect` & `raster_bounds` | `core:math` only |
| `ui/scene.odin` | 366 | `Window`, double-buffered `Buffer`, builder & clip stack, `Frame_Error.Queue_Full`, `close_requested`, `closing()`, `Command`, `scene_pick`, `window_allocate_id` | `core:mem` only |
| `ui/input.odin` | 326 | `Effects`, capture/cancel/focus/deactivate/commit transitions, synchronous `deliver`, reentrant FIFO saturation handling, guaranteed `window_close` | Package-local `ui` only |
| `ui/scene_test.odin` | 1099 | 40 `@(test)` procedures covering geometry, clips, picking, ownership, allocation failure, input, delivery, queue saturation, and close rejection | `core:mem`, `core:testing` |
| `ui/scene.qnt` | 342 | Finite independent Quint model (`init`, `step`, `safe`, independent `foldHit` oracle & `tableRule`) — unchanged since exhaustive TLC run | Pure Quint 0.35.0 |
| `ui/replay/main.odin` | 347 | Test-only ITF replay runner under `mem.Tracking_Allocator` — unchanged | `core:fmt`, `core:mem`, `core:os`, `../../vendor/raven/quint-odin`, `..` |
| `ui/Geometry.lean` | 133 | Core Lean integer-interval intersection theorems (closed & half-open, disjoint, touching, nested, 2D) — unchanged | Core Lean only (`unfold`, `omega`) |
| `.raven/ui/capture_reorder.itf.json` | 10 | Hand-written 6-row positive trace (press B, reorder BA, move out, release over A) | Test fixture |
| `.raven/ui/wrong_winner.itf.json` | 6 | Hand-written negative trace (deliberately wrong winner `hit = 1` vs actual `2`) | Negative test fixture |
| `ui/design.md`, `ui/implementation.md`, `ui/tests.md` | — | Design contract, implementation record, test handoff | Reference docs |

No AppKit, Metal, Objective-C, Rust, or Raven code is imported by the shipping `ui` package. No source files outside `ui/` were edited by this review.

---

## Independent Verification Evidence

All commands were executed in the foreground from `/Users/taco/gits/tacogips/gekko` after the final `ui/geometry.odin` edit (`Dec 14 19:34:51 2026`), with complete logs recorded under `.raven/`.

| Check | Command | Exit | Log Path | Result / Evidence |
| --- | --- | --- | --- | --- |
| Odin version | `odin version` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-odin-version.log` | `odin version dev-2026-12-nightly:709b1cf` |
| Odin vet (`ui`) | `odin check ui -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-vet-ui.log` | Clean (0 bytes output, exit 0) |
| Odin unit & allocator tests | `odin test ui -out:.raven/ui-test` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-test.log` | `Finished 40 tests in 1.059ms. All tests were successful.` Memory tracking enabled; 0 leaks, 0 bad frees |
| Build replay runner | `odin build ui/replay -out:.raven/ui-review2-replay` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-replay-build.log` | Clean build (0 bytes output, exit 0) |
| Hand-written positive trace | `.raven/ui-review2-replay .raven/ui/capture_reorder.itf.json` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-trace-ok.log` | `Replayed 1 traces` (0 leaks under tracking allocator) |
| Hand-written negative trace | `.raven/ui-review2-replay .raven/ui/wrong_winner.itf.json` | `1` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-trace-neg.log` | Fails as required: `field hit: expected 1, actual 2` at step 1 (`commit`), `FAILED trace .raven/ui/wrong_winner.itf.json` |
| Quint type/syntax check | `.raven/raven quint check ui/scene.qnt` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-quint-check.log` | Clean (0 bytes output, exit 0) |
| Quint differential test (design seed) | `RAVEN_RUNNER=ui/replay .raven/raven quint test ui/scene.qnt safe 50 40 42` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-quint-test-42.log` | `ITF directory .raven/traces.3337723465 (seed 42)`, `[ok] No violation found (595ms at 84 traces/second)`, `Replayed 50 traces` |
| Lean interval proof & axiom audit | `mise exec -- .raven/raven lean prove ui/Geometry.lean` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-lean.log` | `axiom audit ok: ui/Geometry.lean (37 declarations, 34 theorems, only propext/Classical.choice/Quot.sound)` |
| Combined CI gate | `mise run test:ui` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review2-mise-test-ui.log` | Built `.raven/raven`, passed 40 Odin tests (`1.012ms`), `quint check`, `quint test` (`ITF directory .raven/traces.1401581504`, seed `12345`, 100 traces × 60 steps, `1670ms`), and `lean prove` (`Finished in 16.78s`) |
| Exhaustive TLC verification (prior, spec unchanged) | `(cd .raven/ui-review-tlc && "$root/.raven/raven" quint verify "$root/ui/scene.qnt" --backend tlc --max-steps 4 --invariant safe)` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/ui-review-tlc.log` | `ui/scene.qnt` is unmodified since this run: `2580929 states generated, 1646 distinct states found, 0 states left on queue`, depth 8, `[ok] No violation found (15693ms)` |

> Note: An initial test run raced with the `19:34:51` update to `ui/geometry.odin` that added the pre-`min`/`max` NaN guard in `raster_bounds` and `clip_intersect`, briefly observing `test_raster_bounds_reject_nonfinite_results` fail on `Clip{b = Bounds{t_nan(), 0, 10, 10}}` before the guard landed. Every check in the table above was subsequently run against the updated tree and passed cleanly.

---

## Resolution of Prior Review Findings

1. **Reentrant queue saturation dropping `window_close` or deferred `commit_frame` — RESOLVED.**
   - `Window.close_requested` (`ui/scene.odin:96`) decouples reentrant `window_close` from the 16-entry `pending` FIFO so saturation can never drop close (`ui/input.odin:320-323`). `deliver` drains earlier queued ops first, then executes `Pending{kind = .Close}` and calls `release_buffers(w)` (`ui/input.odin:292-310`). Once `close_requested` is set, `enqueue` ignores later reentrant mutations (`ui/input.odin:217-219`).
   - `commit_frame` checks `enqueue(w, Pending{kind = .Commit})` when `w.delivering`: on saturation it aborts staging, records `w.deferred_error = .Queue_Full`, and returns `Frame_Error.Queue_Full` instead of `.Deferred` (`ui/input.odin:256-267`, `ui/scene.odin:53`).
   - Verified by `test_saturated_queue_reports_failed_deferred_commit` and `test_close_is_guaranteed_when_queue_is_saturated` (`ui/scene_test.odin:975-1021`).

2. **Staging allowed during `window_close` deactivation delivery — RESOLVED.**
   - `closing(w)` (`ui/scene.odin:144-146`) returns `w.close_after || w.close_requested`.
   - `begin_frame`, `builder_ready` (guarding `push_clip`, `pop_clip`, `add_*`), and `commit_frame` all reject with `.Not_Initialized` while `closing(w)` is true; `commit_frame` checks `closing(w)` before `w.delivering` and discards any open builder via `abort_frame(w)` (`ui/scene.odin:170-172, 208-210`; `ui/input.odin:250-255`).
   - Verified by `test_builders_are_rejected_while_close_delivers` and `test_open_builder_is_discarded_when_close_is_requested_from_sink` (`ui/scene_test.odin:1051-1099`).

3. **`test_failed_commit_keeps_committed_scene_under_allocation_failure` only tested `begin_frame` failure — RESOLVED.**
   - `ui/scene_test.odin:600-621` now warms both buffers with two `fx_publish` calls, asserts `begin_frame` returns `.None` under `fa.budget = 0`, forces growth failure mid-build inside the `add_target` loop, asserts `testing.expect(t, failed)`, and verifies `commit_frame` returns `.Allocation_Failed` with `!w.building`, intact committed scene/capture/focus, and zero leaks.

4. **`raster_bounds` handling of hand-constructed invalid/overflowing clips — RESOLVED.**
   - `raster_bounds` (`ui/geometry.odin:147-166`) checks `!(c.b.x0 < c.b.x1 && c.b.y0 < c.b.y1)` before calling `max`/`min` (preventing float `min`/`max` from silently discarding `NaN` operands) and validates `rect_valid(out)` before returning `ok = true`. `clip_intersect` (`ui/geometry.odin:120-138`) similarly guards `!(parent.b.x0 <= parent.b.x1 && parent.b.y0 <= parent.b.y1)` before `max`/`min`.
   - Verified by `test_raster_bounds_reject_nonfinite_results` (`ui/scene_test.odin:241-253`).

5. **Stale documentation notes — RESOLVED.**
   - `ui/design.md:82` now references `.raven/raven quint replay` and `.raven/raven quint verify`.
   - `ui/tests.md:49-53` removed the stale `"Not yet run"` remarks under `Differential tests`.

---

## Contract, Formal, Test, and Ownership Audit

- **Source requirements (`ui/design.md`):** Geometry preserves logical top-left coordinates, f32 right/bottom sums, Bukko inclusive overlay containment (with `F32_MAX` stand-in for `+Inf` upper bounds), GPUI half-open ordinary containment, strict finite representable viewports, distinct sticky `EMPTY_CLIP`, exact unexpanded `raster_bounds`, reverse paint-order picking with pass-through decorations and blockers, and the complete input transition table including nonfinite point handling.
- **Formal contract (`ui/scene.qnt`, `ui/replay/main.odin`, `ui/Geometry.lean`):** The independent Quint model and `foldHit` oracle remain verified across all 1,646 distinct states (TLC) and matched on all 16 columns across 150 randomized traces (`seed 12345` and `seed 42`) plus positive/negative hand-written ITF traces. Lean proofs cover closed and half-open integer interval intersections using core Lean only with no custom axioms.
- **Memory ownership & frame transaction (`ui/scene.odin`, `ui/input.odin`):** Double-buffered `Window` ownership is strictly pointer-based with value-only `Command` records, borrowed read-only `window_commands` views, atomic swap on `op_commit`, full rollback on first builder error or allocation failure, zero per-event heap allocation, and leak-free teardown under `window_close` even under queue saturation or open staging builders.

---

## Non-Blocking Notes (Informational)

1. **[Info] `activate(w)` checks `!w.close_after` instead of `!closing(w)` (`ui/input.odin:240-244`).**
   If a sink calls `window_close(w)` on a deactivated window and then calls `activate(w)` before earlier queued input events drain, `w.active` flips to `true` for those already-queued ops prior to `Pending{kind = .Close}` running. Teardown and close still succeed cleanly, and no new ops can be enqueued once `w.close_requested` is set, so this is harmless in practice; changing `!w.close_after` to `!closing(w)` would make it fully uniform with the builder guards.
2. **[Info] `bounds_contains` in `.Overlay` mode with hand-constructed `NaN` upper bounds (`ui/geometry.odin:92`).**
   `min(b.x1, F32_MAX)` cannot receive `NaN` from any `Bounds` created by `rect_bounds` or `Window`, so all public window/rect paths are safe. Only a direct struct literal `Bounds{0, 0, NaN, 10}` passed to `bounds_contains(..., .Overlay)` would have `min(NaN, F32_MAX)` evaluate to `F32_MAX`.
3. **[Info] Stale unchecked status notes in `ui/tests.md` and `ui/implementation.md`.**
   `ui/tests.md:56-72` and `ui/implementation.md:102-106` still describe the five corrective changes as unchecked because the prior worker lacked shell access. This review has now executed all three requested commands and verified them; those docs can be updated in a housekeeping pass if desired.
