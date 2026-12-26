# Metal Slice Review

## Verdict

**CHANGES REQUESTED (narrow, `metal/demo/main.odin` only) — The core `metal` renderer, shaders, Lean proofs, and all 17 automated CPU/GPU tests pass cleanly under `mise run test:metal` and `odin test -vet`; all 5 prior findings are resolved, except that the newly added Objective-C blocks in `metal/demo/main.odin` use fake global blocks (`Block_createGlobalWithParam`) freed manually with `free()`, creating use-after-free windows during shutdown.**

Independent verification confirms that the current working tree builds cleanly under Odin `dev-2026-12` with `-vet`, passes `mise run test:metal` (17/17 tests including the new `renderer_state_and_validation` negative/lifecycle test and updated `gpu_matches_cpu_model` skipped-quad ordering test, `.raven/metal-demo` build, and `.raven/raven lean prove metal/Geometry.lean`), passes `odin test metal -vet -define:ODIN_TEST_LOG_LEVEL=debug` with zero Odin allocator leaks, and links `.raven/metal-demo` strictly against macOS system frameworks.

All prior **High** and **Medium** findings in `metal/renderer.odin`, `metal/gpu_test.odin`, `metal/Geometry.lean`, and `metal/demo/main.odin` were addressed. However, code and binding review of the correction pass found one **Medium** Objective-C block lifetime defect and one **Low** `--smoke` exit-code defect in `metal/demo/main.odin`, plus one **Low** doc hygiene nit in `metal/implementation.md`.

## Scope and Diff Reviewed

Reviewed the working-tree diff over commit `22a8d99` (`Render clipped quads with macOS Metal and verify offscreen output`) and untracked files under `metal/`:

- `metal/design.md` (contract and verification plan)
- `metal/Geometry.lean` (header comment updated; 15 theorems proved)
- `metal/geometry.odin` (unchanged; pure CPU validation, coverage, NDC)
- `metal/shaders.metal` (unchanged; embedded MSL vertex/fragment shaders)
- `metal/renderer.odin` (`NS.scoped_autoreleasepool()`, nil checks, uniform heap-owned `renderer_init` error strings, nil-safe/idempotent `renderer_destroy`)
- `metal/demo/main.odin` (`startup`/`teardown` reverse-order ownership, `stop_loop` wakeup, `Gpu_Stats` completion handler, zero-extent frame skipping, `--smoke` mode; built only, never launched)
- `metal/geometry_test.odin`, `metal/geometry_boundary_test.odin`, `metal/gpu_test.odin`, `metal/lifecycle_test.odin` (new)
- `metal/implementation.md`, `metal/tests.md`
- Cross-checked against bindings in `.raven/bindings/{Foundation,Metal,MetalKit,AppKit}`.

### Scope & Platform Compliance

- **macOS Metal exclusively:** Pass. All imports under `metal/` are Odin `base:`, `core:`, and toolchain `vendor:darwin/{Metal,MetalKit,AppKit}` (plus `metal/demo` importing `..`). `otool -L .raven/metal-demo` lists only macOS system frameworks (`AppKit`, `Metal`, `MetalKit`, `Foundation`, `QuartzCore`, `CoreGraphics`, `CoreFoundation`, `libobjc`, `libSystem`). No other platforms, backend abstractions, emulation, or third-party packages.
- **Isolation from `ui/`:** Pass. `metal/` neither imports nor modifies `ui/`.
- **Minimal scene boundary & shared pass:** Pass. `Rect`, `Quad`, `Pixel_Box`, and `encode_quads` preserve the `design.md` boundary and API signatures; both `metal/demo/main.odin` and `metal/gpu_test.odin` call `encode_quads`, and only `demo/main.odin` calls `presentDrawable`.
- **No visible demo launch:** Pass. `.raven/metal-demo` (including `--smoke`) was built only and never executed.

## Independent Verification Evidence

All commands were executed in the foreground from `/Users/taco/gits/tacogips/gekko` with complete stdout/stderr logs captured under `.raven/`. `.raven/metal-demo` was never launched.

| Check | Command | Final Exit Status | Complete Log Path | Result |
| --- | --- | --- | --- | --- |
| Odin toolchain | `odin version` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/metal-review2-odin-version.log` | `odin version dev-2026-12-nightly:709b1cf` |
| Static check (`metal`) | `odin check metal -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/metal-review2-check.log` | Clean (no warnings/errors) |
| Static check (`metal/demo`) | `odin check metal/demo -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/metal-review2-demo-check.log` | Clean (no warnings/errors) |
| Independent suite (`mise`) | `mise run test:metal` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/metal-review2-mise-test-metal.log` | Rebuilt `.raven/raven`, **17/17 tests passed** in 74.909 ms, built `.raven/metal-demo`, Lean axiom audit ok (`16 declarations, 15 theorems, only propext/Classical.choice/Quot.sound`) |
| Vetted tests + memory tracking | `odin test metal -out:.raven/metal-test -vet -define:ODIN_TEST_LOG_LEVEL=debug` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/metal-review2-test-vet.log` | **17/17 passed** in 287.117 ms; zero Odin allocator leaks |
| Linked frameworks check | `otool -L .raven/metal-demo` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/metal-review2-demo-otool.log` | Only macOS system libraries/frameworks |

Note on the `test` handoff risks: `math.inf_f64(1)`, `NS.Block_createGlobalWithParam` generic deduction, and `auto_cast` from `^NS.Block` all compile cleanly under Odin `dev-2026-12` with `-vet`.

Interactive window checks (close, live resize, minimize/restore, multi-display scale changes) and unattended `.raven/metal-demo --smoke` execution remain outside this review pass because launching visible demos is prohibited here.

## Prior Findings Recheck

| Prior Finding | Status | Verification against Current Working Tree |
| --- | --- | --- |
| 1. [High] Unbalanced ObjC ownership & missing nil checks (`demo/main.odin`) | **Resolved** (follow-up block lifetime issue tracked as Finding 1 below) | `App` stores `window_delegate` (`+1`), `startup` nil-checks `window`, `view`, and `window_delegate`, `stop_loop` and `teardown` call `MTK.View_setOdinDelegate(app.view, nil)`, and `teardown` is idempotent/nil-safe: detaches window delegate & `contentView`, drains GPU, calls `renderer_destroy`, and releases `window_delegate`, `view`, `window` in reverse order. |
| 2. [High] `fail()` / `windowWillClose` calling `stop(nil)` without waking loop | **Resolved** | `stop_loop()` (`demo/main.odin:75-89`) guards with `app.stopping`, pauses & detaches `app.view`, calls `nsapp->stop(nil)`, and posts an `.ApplicationDefined` `NSEvent` via `AK.Event.otherEventWithType` + `nsapp->postEvent(ev, true)`. Used by both `fail()` and `windowWillClose`. |
| 3. [Medium] Async GPU errors dropped, missing `NSError` text, zero-size drawables fatal | **Resolved** | Every frame attaches a completion handler before `commit()` (`demo/main.odin:190-192`) that records completion/failure counts and first `NSError.localizedDescription` atomically in static `Gpu_Stats` without capturing borrowed frame memory (`demo/main.odin:98-117`). Main thread reports failures in `draw_in_view`, `smoke_tick`, and `teardown()`. Nil/zero-extent drawable textures and non-finite/non-positive bounds skip the frame (`demo/main.odin:162-173`). |
| 4. [Medium] Missing autorelease pools & mixed `renderer_init` error ownership (`renderer.odin`) | **Resolved** | `renderer_init`, `renderer_destroy`, and `encode_quads` open `NS.scoped_autoreleasepool()`; all `renderer_init` allocations are nil-checked with reverse-order unwind; `renderer_init` uniformly returns `""` or a heap string allocated with `allocator` (freed by all callers in `demo/main.odin`, `gpu_test.odin`, `lifecycle_test.odin`); `encode_quads` returns static literals only. |
| 5. [Low] Negative/lifecycle test gaps, skipped-quad ordering, stride guards, doc hygiene | **Resolved** | `lifecycle_test.odin` (`renderer_state_and_validation`) tests nil/uninitialized/destroyed renderer, repeated destroy, double init (with `delete`), nil command buffer/descriptor/texture, wrong pixel format (`RGBA8Unorm`), and 5 invalid logical extents; `gpu_matches_cpu_model` places a sub-pixel sliver and a `NaN` quad between three overlapping drawn quads across 5 sizes; `render_offscreen` validates `0 < w, h <= 16384` before allocating and checks stride arithmetic; `check_scene` drops unused `w, h`; `Geometry.lean:5` comment updated. |

## Remaining Findings

### 1. [Medium] Premature `free()` of Non-Refcounted Global Blocks (`app.gpu_block`, `app.smoke_block`) in `metal/demo/main.odin`

- **Location:** `metal/demo/main.odin:53-54`, `98-117`, `268-302`, `313-318`, `372-386`.
- **Contract:** `metal/design.md:50-51` requires balanced Objective-C ownership and safe completion reporting without freeing objects still held by Metal or AppKit.
- **Detail (verified against `.raven/bindings/Foundation/Foundation_extras_block.odin:75-109`):**
  `NS.Block_createGlobalWithParam` allocates an `Internal_Block_Literal` via Odin's `new()` with `isa = &_NSConcreteGlobalBlock` and `flags = BLOCK_IS_GLOBAL`. Because `BLOCK_IS_GLOBAL` is set, Apple's `_Block_copy` / `_Block_release` do **not** reference-count the block — `_Block_copy` returns the raw pointer and `_Block_release` reads `block->flags` to confirm `BLOCK_IS_GLOBAL` before returning. Manually calling Odin `free(app.gpu_block)` / `free(app.smoke_block)` in `teardown()` introduces three use-after-free windows:
  1. **Drain-timeout UAF (`demo/main.odin:269-276`, `295-298`):** If the 5 s `DRAIN_DEADLINE` expires with `finished < submitted`, `teardown()` breaks out of the loop and still unconditionally calls `free(app.gpu_block)` while in-flight `MTLCommandBuffer` instances hold raw pointers to it. Any command buffer completing before process exit jumps through freed memory.
  2. **Post-callback `_Block_release` race (`demo/main.odin:116`, `269`, `295-298`):** `gpu_completed` increments `s.finished` *before* returning to Metal's completion dispatcher, which subsequently calls `_Block_release(block)` and dereferences `block->flags`. Waiting for `finished == submitted` does not establish a happens-before edge with `_Block_release` completing on Metal's thread.
  3. **`NSTimer` autorelease-pool ordering (`demo/main.odin:258-261`, `299-302`, `378-382`, `392-393`):** `scheduledTimerWithTimeInterval_repeats_block` returns an autoreleased `NSTimer` owned by `run_app()`'s outer `AutoreleasePool`, which drains *after* `teardown()` returns. Calling `free(app.smoke_block)` inside `teardown()` frees the block before the autoreleased timer is deallocated.
- **Action:**
  - Replace `NS.Block_createGlobalWithParam` with `NS.Block_createLocalWithParam` for both `app.gpu_block` and `app.smoke_block` (`Foundation_extras_block.odin:28,103-108` creates a `+1` reference-counted `_NSConcreteMallocBlock` via Objective-C `"copy"`, nil-check the returned `^NS.Block`).
  - In `teardown()`, replace `free(app.gpu_block)` / `free(app.smoke_block)` with `app.gpu_block->release()` / `app.smoke_block->release()`.
  - Because `app` is package-level static storage, `&app.gpu` remains valid for the lifetime of the process while Metal/Foundation reference counting guarantees neither block is freed until all command buffers and timers have released it.

### 2. [Low] `--smoke` Exits `0` If the Window Closes Before All Stages Complete

- **Location:** `metal/demo/main.odin:6-8`, `345-350`, `407-415`.
- **Detail:** The file header and `metal/implementation.md:60` specify that `--smoke` exits `0` only if every scripted step (initial GPU completion, resize, resized GPU completion, close) was observed. However, `windowWillClose` calls `stop_loop()` without checking whether `app.stage == .Closing`, and `run_app()` returns `1 if app.failed else 0`. If the window closes early during `--smoke`, `app.failed` remains `false` and the process exits `0`.
- **Action:** After `nsapp->run()` returns (before `teardown()`), check:
  ```odin
  if app.smoke && !app.failed && app.stage != .Closing {
      fmt.eprintfln("gekko metal demo: smoke closed early in stage %v", app.stage)
      app.failed = true
  }
  ```

### 3. [Low] Integration Snippet in `metal/implementation.md` Omits `delete(err)`

- **Location:** `metal/implementation.md:22`.
- **Detail:** The correction pass made `renderer_init` uniformly return heap-owned error strings that callers must `delete(err)` (documented in `metal/renderer.odin:41-43` and `metal/implementation.md:51`), but the integration code snippet at `metal/implementation.md:22` still reads `if err := gm.renderer_init(&r); err != "" { /* report, exit */ }` without `delete(err)`.
- **Action:** Update line 22 to include `defer delete(err)` / `delete(err)` so callers copying the snippet do not leak on init failure.

## Summary of Audited Contract Areas

| Area | Status | Notes |
| --- | --- | --- |
| Coverage math & invariants (`geometry.odin`, `Geometry.lean`) | Pass | Exact match to `design.md` invariants 1–3; `#assert` layout checks match `shaders.metal`; Lean axiom audit clean (`exit=0`) |
| Metal pipeline, lifecycle & error ownership (`renderer.odin`, `shaders.metal`) | Pass | Real MSL compiled on Metal device; `NS.scoped_autoreleasepool()` in all entry points; nil-checked allocations; uniform heap-owned `renderer_init` errors and static `encode_quads` errors |
| CPU, lifecycle & GPU test suite (`*_test.odin`) | Pass | All 17 tests pass under `mise run test:metal` and `odin test -vet -define:ODIN_TEST_LOG_LEVEL=debug` (`exit=0`, zero Odin allocator leaks), including negative validation/state tests and mid-slice skipped-quad ordering |
| AppKit demo ownership & smoke lifecycle (`demo/main.odin`) | Needs 1 narrow fix | Prior Findings 1–3 fixed; replace `Block_createGlobalWithParam` + `free()` with refcounted `Block_createLocalWithParam` + `->release()` (Finding 1) and fail `--smoke` on premature window close (Finding 2) |
