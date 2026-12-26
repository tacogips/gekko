# Bridge Slice Review (Correction Pass)

## Verdict

**CHANGES REQUESTED — Prior Findings 2, 3, 4, and 5 are resolved, `bridge/bridge.odin` (`command_quad` now `@(private)`), `bridge/model.odin`, `bridge/Bridge.lean`, and `bridge/demo` compile cleanly with `-vet`, and 29/30 Odin tests pass with zero allocator leaks; however, `mise run test:bridge` fails on the newly added `bridge.hover_does_not_move_the_card` test, and the `bridge/demo/main.odin` rewrite introduced a High-severity Objective-C block lifetime bug (`NS.Block_createGlobalWithParam` + `free()`) plus a `--smoke` early-close false-pass gap.**

Only the coordinator should launch `.raven/bridge-demo --smoke`, and only after the findings below are fixed and `mise run test:bridge` exits `0`.

## Scope and Diff Reviewed

Reviewed the current state of `bridge/` against all six findings from the prior review, `AGENTS.md`, `bridge/design.md`, `ui/{geometry,scene,input}.odin`, `metal/{geometry,renderer}.odin`, `metal/demo/main.odin`, and the Odin `dev-2026-12` Darwin bindings (`core/sys/darwin/Foundation/{Foundation_extras_block.odin,NSTimer.odin}`, `vendor/darwin/AppKit/{NSEvent.odin,NSView.odin,AppKit_extras_delegates.odin}`):

- `bridge/bridge.odin` (`command_quad` now `@(private)`)
- `bridge/model.odin` (candidate-state isolation in `model_build`)
- `bridge/demo/main.odin` (ownership/teardown rewrite, `stop_loop`, `gpu_completed`, `event_point`, `make_view_class`, `--smoke` driver; built only, never launched)
- `bridge/bridge_test.odin` (6 new review tests; 30 total tests with `bridge/boundary_test.odin`)
- `bridge/Bridge.lean`, `bridge/implementation.md`, `bridge/tests.md`

### Scope & Platform Compliance

- **Work confined to `bridge/` and `.raven/`:** Pass. No changes to `ui/`, `metal/`, or shader interfaces by the bridge slice.
- **macOS AppKit and MetalKit only, no external dependencies:** Pass. `otool -L .raven/bridge-demo` links strictly against macOS system frameworks and libraries (`AppKit`, `Metal`, `MetalKit`, `Foundation`, `QuartzCore`, `CoreGraphics`, `CoreFoundation`, `libobjc`, `libSystem`).
- **No visible launches in tests:** Pass. `.raven/bridge-demo` was built only and never launched.
- **Formal contract (`bridge/Bridge.lean`):** Pass. Clean proof and axiom audit (`32 declarations, 19 theorems`, Lean core only).

## Independent Verification Evidence

All commands were executed in the foreground from `/Users/taco/gits/tacogips/gekko` with complete outputs captured under `.raven/`. `.raven/bridge-demo` was not launched.

| Check | Command | Final Exit Status | Complete Log Path | Result |
| --- | --- | --- | --- | --- |
| Odin toolchain | `mise exec -- odin version` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/bridge-review2-odin-version.log` | `odin version dev-2026-12-nightly:709b1cf` |
| Mise bridge suite | `mise run test:bridge` | `1` | `/Users/taco/gits/tacogips/gekko/.raven/bridge-review2-mise-test-bridge.log` | **FAILED** at `odin test bridge`: 29/30 passed, 1 failed (`bridge.hover_does_not_move_the_card`: `expected m.log_count to be 0, got 1`); zero allocator leaks |
| Static check (`bridge`) | `mise exec -- odin check bridge -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/bridge-review2-check.log` | Clean (no warnings/errors) |
| Static check (`bridge/demo`) | `mise exec -- odin check bridge/demo -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/bridge-review2-demo-check.log` | Clean (no warnings/errors) |
| Vetted unit + boundary tests | `mise exec -- odin test bridge -out:.raven/bridge-test -vet` | `1` | `/Users/taco/gits/tacogips/gekko/.raven/bridge-review2-test-vet.log` | **FAILED**: 29/30 passed, 1 failed (`bridge.hover_does_not_move_the_card` at `bridge_test.odin:732`); zero allocator leaks |
| Demo build (no run) | `mise exec -- odin build bridge/demo -out:.raven/bridge-demo` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/bridge-review2-demo-build.log` | Built `.raven/bridge-demo` cleanly |
| Linked frameworks check | `otool -L .raven/bridge-demo` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/bridge-review2-demo-otool.log` | Only macOS system frameworks/libraries |
| Lean formal proof | `.raven/raven lean prove bridge/Bridge.lean` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/bridge-review2-lean.log` | `axiom audit ok: bridge/Bridge.lean (32 declarations, 19 theorems, only propext/Classical.choice/Quot.sound)` |

## Disposition of Prior Findings (1–6)

| Prior Finding | Status | Verification Notes |
| --- | --- | --- |
| 1. [High] ObjC ownership, delegate detach, startup nil checks, teardown ordering (`bridge/demo/main.odin`) | **Partially fixed — new block-lifetime regression** | `window_delegate` is now stored, nil-checked, detached (`setDelegate(nil)`), and released; `MTK.View_setOdinDelegate(app.view, nil)` and `setContentView(nil)` are called; `delete(err)` frees `renderer_init` errors; all startup allocations check nil and unwind via `teardown()`. However, the rewrite introduced `NS.Block_createGlobalWithParam` + `free()` for `gpu_block`/`smoke_block` (see **Remaining Finding 2**). |
| 2. [High] `stop` without run-loop wakeup & active callbacks after `fail()` (`bridge/demo/main.odin`) | **Resolved** | Idempotent `stop_loop()` sets `app.stopping = true` and `app.running = false`, guards `app.view != nil`, pauses and detaches via `MTK.View_setOdinDelegate(app.view, nil)`, calls `nsapp->stop(nil)`, and posts a synthetic `.ApplicationDefined` event. Both `fail()` and `windowWillClose` call `stop_loop()`. |
| 3. [High] Nil/zero-pixel drawable, nonfinite bounds, dropped async GPU errors (`bridge/demo/main.odin`) | **Resolved** (pending block fix in Finding 2) | `draw_in_view` skips nil/mismatched/zero-extent textures, nonfinite/collapsed bounds, and `.Bad_View`/`.Closed` builds. `gpu_completed`, `check_gpu`, and `teardown` record and log async `NSError` text atomically. |
| 4. [Medium] Premature `m.card`/`m.card_placed` mutation in `model_build` (`bridge/model.odin`) | **Resolved** | `model_build` rejects nonpositive, NaN, infinite, and `> max(f32)` extents before touching state, computes a local candidate `card`, and writes `m.card`/`m.card_placed` only after `ui.commit_frame` succeeds. Verified by passing `rejected_viewport_leaves_card_state_untouched`. |
| 5. [Medium] `convertPoint:fromView:`, `"B@:"` BOOL encodings, `class_addMethod` checks, typed `makeFirstResponder` (`bridge/demo/main.odin`) | **Resolved** | `event_point` calls `view->convertPoint_fromView(loc, nil)` before subtracting `bounds.origin` and flipping `h - ly`; `send_mouse` uses the exact inverse with `convertPoint_toView(local, nil)`; `acceptsFirstResponder`/`resignFirstResponder` use `"B@:"` and `class_addMethod` failures dispose the class pair; `app.window->makeFirstResponder(app.view)` is typed. |
| 6. [Low] Test gaps and `command_quad` visibility (`bridge/bridge.odin`, `bridge/bridge_test.odin`) | **Partially fixed — 1 new test fails** | `command_quad` is now `@(private)`. Five of the six added tests pass (`focus_transfers_between_targets`, `removal_of_captured_focused_target_cancels_before_blur`, `positive_viewport_origin_keeps_absolute_coordinates`, `success_leaves_destination_tail_untouched`, `rejected_viewport_leaves_card_state_untouched`), while `hover_does_not_move_the_card` fails (see **Remaining Finding 1**). |

## Remaining Findings

### 1. [High] `bridge.hover_does_not_move_the_card` Fails `mise run test:bridge`

- **Location:** `bridge/bridge_test.odin:724-735`.
- **Evidence:** `mise run test:bridge` and `mise exec -- odin test bridge -out:.raven/bridge-test -vet` both exit `1` with:
  `[bridge_test.odin:732:hover_does_not_move_the_card()] expected m.log_count to be 0, got 1`
- **Root Cause:** `ui.input_move` (`ui/input.odin:72-84`) intentionally delivers a hover `.Move` effect to the picked target when `w.capture == ui.NO_ID`. In the test, the first call `model_move(&m, CARD_PRESS)` hits `m.id_card` (`{5.5*U, 2.2*U}` is inside the card and above the blocker strip), so `ui.deliver` invokes `sink`, which records the `.Move` effect (`m.log_count` becomes `1`) and correctly ignores it for drag (`m.card`, `m.drag.active`, and `m.dirty` remain unchanged). The second call `model_move(&m, off(CARD_PRESS, 40, 40))` lands at `{452.5, 205}`, which hits the `blocker` strip (`y in [187.5, 225)`) and emits no effect. The test incorrectly asserted `m.log_count == 0`.
- **Action:**
  - Update `hover_does_not_move_the_card` in `bridge/bridge_test.odin` to assert the actual `ui` + `model` contract: hover over `m.id_card` delivers `.Move` to `m.id_card` (e.g., `expect_log(t, &m, {.Move}, {m.id_card})`, and optionally test a second non-blocked hover point on `m.id_card` or `m.id_a` as well as a blocked/miss point) while `m.card == start`, `!m.drag.active`, and `!m.dirty`.
  - Re-run `mise run test:bridge` and `mise exec -- odin test bridge -out:.raven/bridge-test -vet` until all 30/30 tests pass, and update `bridge/tests.md` with the verified results, exit status, and log paths.

### 2. [High] Objective-C Block Lifetime / Use-After-Free Hazard in `bridge/demo/main.odin` (`Block_createGlobalWithParam` + `free()`)

- **Location:** `bridge/demo/main.odin:215`, `497-505`, `524-531`, `546-551`, `629-639`.
- **Contract:** `bridge/design.md:46,54` requires matching `metal/demo/main.odin` for ownership/teardown and ensuring GPU/timer callbacks never run against freed memory.
- **Detail (verified against `core/sys/darwin/Foundation/Foundation_extras_block.odin:76-109`):**
  - `NS.Block_createGlobalWithParam` allocates an `Internal_Block_Literal` via Odin's allocator and sets `isa = &_NSConcreteGlobalBlock` and `flags = BLOCK_IS_GLOBAL`.
  - In Apple's `libclosure`, `Block_copy` and `Block_release` on a `BLOCK_IS_GLOBAL` block are **no-ops** that return the raw pointer without copying or refcounting. Consequently, the comment at line 215 (`// ^Block -> ^Objc_Block; copied by Metal`) is false for global blocks: Metal command buffers and `NSTimer` hold raw pointers to Odin-allocated memory rather than owned copies.
  - This creates three concrete lifetime hazards:
    1. **Post-callback race on `gpu_block`:** In `gpu_completed` (line 145), `sync.atomic_add(&s.finished, 1)` runs *before* `gpu_completed` returns through the block `invoke` trampoline and *before* Metal calls `Block_release(block)` (which reads `block->flags`). `teardown()` can observe `finished == submitted` and call `free(app.gpu_block)` (line 525) while Metal's completion thread is still releasing the block.
    2. **Guaranteed use-after-free on drain timeout:** If the `DRAIN_DEADLINE` loop times out (`bridge/demo/main.odin:499-503`), `teardown()` still executes `free(app.gpu_block)` (line 525) while in-flight Metal command buffers still hold raw pointers to it.
    3. **Premature free of `smoke_block` before autorelease-pool drain:** `free(app.smoke_block)` (line 529) runs in `teardown()` before `run_app()`'s enclosing `AutoreleasePool` drains (line 646), while the autoreleased `NSTimer` may still be pending final release.
- **Action:** Match `metal/demo/main.odin:295-302, 313, 372`:
  - Allocate `app.gpu_block` and `app.smoke_block` with `NS.Block_createLocalWithParam` (which calls Objective-C `copy` on a stack block to produce a properly reference-counted `_NSConcreteMallocBlock`).
  - Release them in `teardown()` with `app.gpu_block->release()` and `app.smoke_block->release()` instead of `free(...)`.

### 3. [Medium] `--smoke` Exits `0` on Premature Window Close Before Completing All Stages

- **Location:** `bridge/demo/main.odin:14-15`, `605-608`, `660-671` (compare `metal/demo/main.odin:411-414`).
- **Detail:** `bridge/demo/main.odin:14-15` promises *"Exit status 0 means every step was observed; anything else is a failure."* However, if the window is closed before `smoke_tick` reaches `app.stage == .Closing`, `windowWillClose` calls `stop_loop()` without marking `app.failed = true`, and `run_app()` never checks `app.stage` after `nsapp->run()` returns. Thus a premature close exits `0` instead of `1`.
- **Action:** Immediately after `nsapp->run()` in `run_app()`, mirror `metal/demo/main.odin:411-414`:
  ```odin
  if app.smoke && !app.failed && app.stage != .Closing {
      fmt.eprintfln("gekko bridge demo: smoke closed early in stage %v", app.stage)
      app.failed = true
  }
  ```

### 4. [Low] Minor Test Assertion and Documentation Hygiene

- **Location:** `bridge/bridge_test.odin:676-679`, `bridge/implementation.md:21`, `bridge/demo/main.odin:624`, `bridge/tests.md:8-33`.
- **Detail:**
  1. `removal_of_captured_focused_target_cancels_before_blur` checks `fx2.items[0].kind == .Cancel` and `fx2.items[1].kind == .Blur` but does not assert `fx2.items[0].id == id` and `fx2.items[1].id == id`.
  2. `bridge/implementation.md:21` and the inline comment at `bridge/demo/main.odin:624` still state that the demo assumes the content view origin equals the window origin, which is stale now that `event_point` and `send_mouse` use `convertPoint_fromView` / `convertPoint_toView`.
  3. `bridge/tests.md` still records the 6 added tests as unverified; update it after fixing Findings 1–3 and re-running the suite.
- **Action:** Assert `.id == id` on both removal effects, update the stale coordinate comments in `bridge/implementation.md` and `bridge/demo/main.odin`, and record the passing 30/30 verification run in `bridge/tests.md`.

## What Remains (Handoff to Fix & Coordinator)

1. **Code/test fixes required before smoke:**
   - Fix `hover_does_not_move_the_card` in `bridge/bridge_test.odin` (Finding 1).
   - Switch `gpu_block` and `smoke_block` in `bridge/demo/main.odin` to `NS.Block_createLocalWithParam` + `->release()` (Finding 2).
   - Fail `--smoke` in `run_app()` if `nsapp->run()` exits before `app.stage == .Closing` (Finding 3).
   - Address Finding 4 hygiene items and update `bridge/tests.md`.
2. **Automated checks to re-run cleanly (`exit 0`):**
   - `mise run test:bridge` (must report 30/30 Odin tests passing, build `.raven/bridge-demo`, and prove `bridge/Bridge.lean`)
   - `mise exec -- odin check bridge -no-entry-point -vet`
   - `mise exec -- odin check bridge/demo -vet`
   - `mise exec -- odin test bridge -out:.raven/bridge-test -vet`
3. **Coordinator-only live check (do not run in tests/workers):**
   - `.raven/bridge-demo --smoke` (launches a native macOS AppKit/MetalKit window to verify live `NSEvent` coordinate conversion, focus outline redraw, clipped drag, GPU completion, and clean close/teardown).
