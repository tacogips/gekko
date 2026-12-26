# Fused Background + CoreText Sprite Composite Pass Review

## Verdict

**APPROVED WITH MINOR REVISIONS (1 Medium, 3 Low)** — The fused single-pass composite implementation (`metal/renderer.odin`, `text/painter.odin`, `text/composite.odin`), differential Metal readback tests (`text/composite_test.odin`, `text/gpu_test.odin`), Lean 4 proof (`text/Composite.lean`), and offscreen A/B benchmark (`text/bench/main.odin`) satisfy the core architectural and correctness requirements and pass every independent check cleanly on Apple M4 Metal hardware under Odin `dev-2026-12` with `-vet`, zero Odin allocator leaks, byte-exact two-pass parity, and a clean Lean 4 axiom audit.

One **Medium** prevalidation gap against `text/composite-design.md` was found: `encode_composite` does not reject non-default `renderTargetWidth`, `renderTargetHeight`, `renderTargetArrayLength`, or `rasterizationRateMap` on `rpd`, even though the design specifies rejecting an alternate render extent that would invalidate full-texture placement (and a smaller explicit render extent can cause `emit_sprites` to emit an out-of-bounds `setScissorRect`). Three **Low** non-blocking findings are also recorded below (exported `emit_quads` defensive guard and empty-quad pipeline bind, single-GPU testable rejection coverage gaps including `sampleCount != 1` plus pending updates to `text/composite-tests.md`, and minor benchmark CLI/reporting edge cases).

## Scope Reviewed

Reviewed the working-tree diffs and new files for the fused composite pass against the user requirements, `text/composite-design.md`, and `.raven/bindings/Metal/MTLRender.odin`:

- `metal/renderer.odin` — new public borrowed-encoder `emit_quads`; `encode_quads_stats` refactored to call `emit_quads`; `= ---` on the 127-record stack batch
- `text/painter.odin` — extracted private `preflight_draws` (with optional `strict_target` mode) and `emit_sprites`; standalone `encode` refactored to call both
- `text/composite.odin` — new `encode_composite` single-pass Clear/Store encoder
- `text/gpu_test.odin` — widened test helper visibility (`@(private)`) and extracted `blit_and_read`
- `text/composite_test.odin` — byte-exact 1x/2x differential GPU readback, known-pixel and CPU-model checks, zero-allocation check, sentinel-preserving failure atomicity
- `text/Composite.lean` — composition trace order, two-pass fold equivalence, and half-open integer scissor/clipping invariants
- `text/bench/main.odin` — standalone offscreen AB/BA benchmark with warmup, GPU timestamps, and CPU encode timing
- `text/composite-design.md`, `text/composite-implementation.md`, `text/composite-tests.md` — design, implementation, and test handoff records

### Scope & Platform Compliance

- **macOS AppKit/Metal only, idiomatic Odin, no GPUI API compatibility:** Pass. Uses only `vendor:darwin/Metal`, `core:sys/darwin/Foundation`, and Odin standard packages; no cross-platform abstractions or external dependencies.
- **File scope:** Pass. Code changes for this feature are confined to `metal/renderer.odin` and `text/` (including `text/bench/`). `metal/shaders.metal`, `text/sprite.metal`, and `metal/geometry.odin` are untouched. (Unrelated working-tree changes in `mise.toml`, `README.md`, `.riela/`, `ime/`, `window/`, etc. predate this feature.)
- **Exact public signature & standalone API preservation:** Pass. `text.encode_composite(p: ^Painter, cmd: ^MTL.CommandBuffer, rpd: ^MTL.RenderPassDescriptor, logical_size: [2]f64, quads: []metal.Quad, draws: []Draw, clear: MTL.ClearColor) -> Error` matches verbatim (`text/composite.odin:32-40`). `metal.encode_quads`, `metal.encode_quads_stats`, and `text.encode` preserve their signatures, defaults, error mappings, and behaviors; downstream packages (`metal/demo`, `bridge`, `ui`, `ime`, `window`) all type-check cleanly.
- **No duplicated rendering loops:** Pass. Quad batching lives solely in `metal.emit_quads` (`metal/renderer.odin:284-322`), sprite drawing lives solely in `emit_sprites` (`text/painter.odin:543-586`), and per-draw validation lives solely in `preflight_draws` (`text/painter.odin:473-534`).
- **No visible windows, no git writes, generated data under `.raven`:** Pass.

## Independent Verification Evidence

Because the implementation and test workers lacked shell approval, every verification command was executed in the foreground during this review from `/Users/taco/gits/tacogips/gekko` with complete stdout/stderr logs captured under `.raven/logs/`.

| Check | Command | Final Exit Status | Complete Log Path | Result |
| --- | --- | --- | --- | --- |
| Odin toolchain | `odin version` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/logs/metal-test.log` | `odin version dev-2026-12-nightly:709b1cf` |
| Metal unit & GPU tests | `odin test metal -out:.raven/metal-test` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/logs/metal-test.log` | **19/19 passed** in 395.127 ms; zero Odin allocator leaks |
| Metal tests (`-vet`) + static checks | `odin check metal -vet -no-entry-point && odin check text -vet -no-entry-point && odin check text/bench -vet && odin test metal -vet -out:.raven/metal-test-vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/logs/metal-test-vet.log` | Clean `-vet`; **19/19 passed** in 313.841 ms |
| Text unit & GPU tests (`-vet`) | `odin test text -vet -out:.raven/text-test` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/logs/text-test.log` | Clean `-vet`; **59/59 passed** in 801.347 ms; zero Odin allocator leaks |
| Composite tests (isolated debug run) | `odin test text -vet -out:.raven/text-test-debug -define:ODIN_TEST_LOG_LEVEL=debug -define:ODIN_TEST_NAMES=composite_matches_two_pass,composite_known_pixels_and_cpu_model,composite_makes_no_odin_allocations,composite_rejects_without_touching_target` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/logs/text-composite-test-debug.log` | **4/4 passed** in 328.756 ms; zero leaks |
| Lean 4 proof & axiom audit | `.raven/raven lean prove text/Composite.lean` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/logs/composite-lean.log` | `definition audit ok: ./metal/Batch.lean (72 declarations, ...)` and `axiom audit ok: text/Composite.lean (72 declarations, 30 theorems, only propext/Classical.choice/Quot.sound)` |
| Benchmark build & default run | `odin build text/bench -o:speed -vet -out:.raven/composite-bench && .raven/composite-bench` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/logs/composite-bench.log` | Apple M4, 1600x1200 (2x), 255 quads, 24 draws, 200 pairs (0 incomplete, 0 untimed): GPU median `4.0130 -> 3.9644 ms` (paired delta `-0.0518 ms`, -1.3%); CPU median `164.21 -> 135.71 us` (paired delta `-26.33 us`, -16.0%) |
| Benchmark (`mise` workloads) | `.raven/composite-bench --pairs 181 --warmup 20 --scale 2 --quads 8 --draws 60` and `--quads 255 --draws 60` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/logs/composite-bench-mise.log` | **8q/60d:** GPU median `0.4607 -> 0.3571 ms` (paired delta `-0.1035 ms`, **-22.5%**, p95 delta `-0.1012 ms`), CPU median `66.96 -> 56.96 us` (-14.4%). **255q/60d:** GPU median `1.7544 -> 1.7278 ms` (paired delta `-0.0314 ms`, -1.8%), CPU median `88.83 -> 76.54 us` (-9.4%). |
| Downstream callers | `odin check metal/demo -vet && odin check bridge -no-entry-point && odin check ui -no-entry-point && odin check ime -no-entry-point && odin check window -no-entry-point` | `0` | (stdout/stderr empty) | Clean |

## Detailed Audit

### 1. Single-Pass Fusion, State Isolation & Cleanup (`metal/renderer.odin`, `text/painter.odin`, `text/composite.odin`)

- **One render pass and one encoder:** `encode_composite` (`text/composite.odin:101-121`) configures attachment 0 (`Clear`/`Store`/clearColor), calls `cmd->renderCommandEncoderWithDescriptor(rpd)` once, immediately checks `enc == nil` (restoring previous `loadAction`, `storeAction`, `clearColor` and returning `.Metal` without ending nil), and immediately installs `defer enc->endEncoding()`.
- **Autorelease pool / defer ordering:** `NS.scoped_autoreleasepool()` (`text/composite.odin:51`) is declared before `defer enc->endEncoding()` (`text/composite.odin:114`). Odin runs defers in LIFO order, so `enc->endEncoding()` is guaranteed to execute while the autorelease pool holding `enc` is still alive.
- **Borrowed-encoder discipline:** Both `metal.emit_quads` (`metal/renderer.odin:284-322`) and `emit_sprites` (`text/painter.odin:543-586`) only borrow `enc` synchronously for the duration of the call; neither opens, ends, retains, releases, stores, or returns `enc`.
- **Pipeline, blending, viewport, and scissor isolation:**
  - `enc->setViewport(MTL.Viewport{0, 0, f64(w), f64(h), 0, 1})` is set once (`text/composite.odin:116`).
  - `metal.emit_quads` runs first against the encoder's default full-target scissor, binds `r.pipeline` (straight-alpha source-over: `SourceAlpha`/`OneMinusSourceAlpha` RGB, `One`/`OneMinusSourceAlpha` alpha), and preserves the 127-instance (`4,064 < 4,096` byte) stack batch with `= ---` (avoiding 4 KiB stack zeroing per pass).
  - If `visible_sprites > 0`, `emit_sprites` rebinds `p.pipeline` (premultiplied source-over: `One`/`OneMinusSourceAlpha` RGB & alpha) and for every visible draw overwrites `setScissorRect`, vertex slot 0 (`setVertexBytes`), fragment slot 0 (`setFragmentBytes`), and fragment texture 0 (`setFragmentTexture`). Neither shader binds samplers or extra slots, so dirty quad bindings cannot bleed into sprite draws.
- **Integer overflow & Retina placement:** `preflight_draws` with `strict_target != nil` (`text/painter.odin:498-524`) checks `left/top ∈ [-2^30, 2^30]` and `width/height ∈ [0, 16384]` before `plan_draw` (`abs(baseline * scale) < 1e9`), so `ox`, `oy`, `ox + width`, and `oy + height` all stay strictly within signed 32-bit `i32` range. Baseline snapping (`floor(baseline * scale + 0.5) + bearing`), independent X/Y scale checks (`scale_matches`), and unclipped NDC rectangle + scissor intersection are preserved verbatim.
- **Zero per-frame heap, wait, or global state:** Verified statically across `encode_composite`, `preflight_draws`, `plan_draw`, `metal.emit_quads`, and `emit_sprites`, and dynamically via `composite_makes_no_odin_allocations` (counting allocator on both `context.allocator` and `context.temp_allocator` reports `0` calls) plus post-encode blit submission on the same command buffer.
- **Standalone `text.encode` compatibility:** `encode` passes `strict_target = nil` to `preflight_draws`, preserving its exact prior check order, error codes, Load/Store behavior, and zero-visible-draw no-op skip.

### 2. Formal Proof (`text/Composite.lean`)

- **Composition order:** Reuses `Gekko.Metal.Batch.batching_correct` from `metal/Batch.lean`. Models quad events (`Ev.quad`) and sprite events (`Ev.sprite`) distinctly (`quad_ne_sprite`), proves `composite_trace` (flattened batched quads followed by visible sprites in slice order), empty-group specializations (`composite_no_quads`, `composite_no_sprites`), exact split boundary (`trace_split`), and `fused_eq_two_pass` (single left-fold over `composite xs ds` from `clear` equals two successive folds over visible quads then visible sprites for any pixel update functions `fq`, `fs`).
- **Clipping & texel bounds:** Models `plan_draw`'s half-open `scissor` (`max(max clip.l ox) 0`, etc.) faithfully (`text/painter.odin:392-395`) and proves exact 3-way membership (`scissor_has`), empty/disjoint rejection (`disjoint_no_pixel`, `empty_scissor_no_pixel`), in-bounds texel indexing `(x - ox, y - oy)` relative to the unchanged origin (`texel_in_bounds`), target bounds (`scissor_in_target`), monotonicity (`scissor_mono`), and invariance of pixels outside the clip (`clip_outside_untouched`).
- **Scope & audit:** Explicitly documents floating-point rounding, shader execution, and blend precision as device-test obligations. Verified cleanly by `.raven/raven lean prove text/Composite.lean` (`exit=0`, 30 theorems, no `sorry`, core axioms `propext`/`Classical.choice`/`Quot.sound` only).

### 3. Tests (`text/composite_test.odin`, `text/gpu_test.odin`)

- **Differential GPU parity:** `composite_matches_two_pass` renders to independent private BGRA8 targets at 1x (`160x64`) and 2x (`320x128`) across `{0, 1, 127, 128, 255}` visible quads (with 4 skipped-quad kinds interspersed and distinct translucent overlaps across the `126/127` batch boundary), transparent and opaque clears, and 3 draw sets (9 overlapping translucent sprites with fractional clips, negative origin, small-then-larger clip, sub-pixel clip, empty sprite, and fully clipped draw; empty slice; inert-only slice), requiring **byte-exact** equality. Also verifies order sensitivity by reversing quads and draws independently and checks zero changed pixels outside a single clipped sprite.
- **Independent oracles & allocation check:** `composite_known_pixels_and_cpu_model` checks exact quad edge pixels, sprite CPU source-over model (tol 2), and full-target clear on `(nil, nil)` over stale pixels. `composite_makes_no_odin_allocations` proves 0 allocator calls and confirms the command buffer remains open for a subsequent blit.
- **Failure atomicity:** `composite_rejects_without_touching_target` seeds a nonuniform sentinel image and verifies 22 invalid inputs (including failing draws positioned after two valid draws alongside 130 visible quads) return the exact `Error`, leave `texture`/`loadAction`/`storeAction`/`clearColor` unmodified, and leave every sentinel pixel byte unchanged when a blit is appended to the same command buffer.

### 4. Benchmark (`text/bench/main.odin`)

- Clean standalone `package main` in `text/bench/`, builds with `-vet -o:speed`, runs completely offscreen with no windows.
- Alternates AB/BA pairs on identical targets/quads/sprites/queue after warmup, excludes setup and blits, measures CPU encode duration separately from `commit`/`waitUntilCompleted`, validates `cmd->status() == .Completed` and ordered GPU timestamps (`GPUStartTime > 0 && GPUEndTime > GPUStartTime`), and reports median/p95/min/max plus paired `fused - two-pass` deltas.
- Measured results on Apple M4 (`1600x1200`, 2x) show consistent reductions in both GPU time (largest relative win `-22.5%` / `-0.1035 ms` on 8 quads + 60 draws where the eliminated tile store/load is a significant fraction of pass cost; `-1.3%` to `-1.8%` / `-0.03` to `-0.05 ms` on heavy 255-quad overdraw workloads) and CPU encode time (`-9.4%` to `-16.0%`).

## Findings

### 1. [Medium / Prevalidation Gap] `encode_composite` Does Not Reject Non-Default `rpd` Render Extent or Array/Rate-Map Overrides

- **Location:** `text/composite.odin:71-86` (compare `text/composite-design.md:94-95`)
- **Detail:** `text/composite-design.md:94-95` explicitly requires: *"Reject an alternate mip, slice, depth plane or render extent that would invalidate full-texture placement."* `encode_composite` checks `att->level()`, `att->slice()`, `att->depthPlane()`, `att->resolveTexture()`, `colors[1..7]->texture()`, `depthAttachment()->texture()`, and `stencilAttachment()->texture()`, but does **not** check:
  - `rpd->renderTargetWidth()` and `rpd->renderTargetHeight()`
  - `rpd->renderTargetArrayLength()`
  - `rpd->rasterizationRateMap()`
  - `resolveTexture()` on unused attachments (`colors[1..7]`, `depthAttachment`, `stencilAttachment`)

  In Metal, `renderTargetWidth`/`renderTargetHeight` default to `0` (meaning use the attachment extents). If a caller passes a descriptor with a non-zero `renderTargetWidth < w` or `renderTargetHeight < h`, `encode_composite` still computes `scale`, viewport, NDC, and `setScissorRect` against `tex->width()` / `tex->height()`. Setting a scissor rect extending past `renderTargetWidth` / `renderTargetHeight` violates Metal's render-encoder scissor contract (triggering Metal API validation failure/crash instead of returning `.Metal` without mutating `rpd`). Similarly, `renderTargetArrayLength() > 1` or a non-nil `rasterizationRateMap()` invalidates standard 2D full-texture placement.
- **Recommended fix:** After snapshotting `w, h` (and before mutating `att`), add a read-only check returning `.Metal`:
  ```odin
  rtw := int(rpd->renderTargetWidth())
  rth := int(rpd->renderTargetHeight())
  if (rtw != 0 && rtw != w) || (rth != 0 && rth != h) ||
     rpd->renderTargetArrayLength() > 1 || rpd->rasterizationRateMap() != nil {
      return .Metal
  }
  ```
  Also check `colors->object(NS.UInteger(i))->resolveTexture() != nil` in the `1 ..< 8` loop and `resolveTexture() != nil` on depth/stencil attachments, and cover these in `composite_rejects_without_touching_target`.

### 2. [Low / API Hardening & Micro-Optimization] Public `metal.emit_quads` Has No Nil Guard and Unconditionally Binds `r.pipeline` on Empty Slices

- **Location:** `metal/renderer.odin:284-294`, `text/composite.odin:117`
- **Detail:**
  1. `emit_quads` is exported (`gekko_metal` has no friend-package visibility) and relies purely on its doc-comment precondition (`r`, `enc`, and `r.pipeline` non-nil). A single cheap guard (`if r == nil || enc == nil || r.pipeline == nil { return }` or `assert`) at entry costs ~1 branch per pass and avoids a nil dereference if another package calls `metal.emit_quads` directly.
  2. When `len(quads) == 0` (e.g., a sprite-only `encode_composite` call), `metal.emit_quads` still issues `enc->setRenderPipelineState(r.pipeline)` before doing zero draws, immediately followed by `emit_sprites` binding `p.pipeline`. Guarding `if len(quads) > 0` in `encode_composite` (or binding `r.pipeline` lazily on first flush in `emit_quads`) avoids the redundant state switch while keeping identical draw counts, stats, and clear behavior.

### 3. [Low / Test Coverage & Documentation] Single-GPU Testable Rejection Paths Uncovered; Test/Implementation Docs Still Mark Checks "Not Run"

- **Location:** `text/composite_test.odin:596-712`, `text/composite-tests.md:3-20,38-39`, `text/composite-implementation.md:4-6,144-163`
- **Detail:**
  1. While a second Metal device and a forced nil encoder are genuinely impractical on a single-GPU Mac, several preflight checks in `encode_composite` (`text/composite.odin:63-81`) and strict `preflight_draws` (`text/painter.odin:500-523`) can be exercised directly on a single GPU: `sampleCount != 1` (explicitly listed in `composite-design.md:168-169`), non-zero mip `level`, `resolveTexture`, extra `colorAttachments[1]`, `depthAttachment`/`stencilAttachment`, non-zero dimensions on a nil-texture sprite, out-of-range sprite `left`/`top`, and a sprite texture lacking `.ShaderRead` or `BGRA8Unorm`.
  2. `text/composite-tests.md` and `text/composite-implementation.md` accurately report that the prior workers could not execute shell commands and still list all four checks as `not run` / `NOT EXECUTED`.
- **Action for Coordinator:** Add single-GPU rejection tests alongside the Finding 1 fix, and update `text/composite-tests.md` (and `text/composite-implementation.md`) with the final exit statuses, log paths, and measured benchmark numbers.

### 4. [Low / Benchmark Ergonomics] `text/bench/main.odin` Rejects Zero Counts and Reports Input Rather Than Visible Counts

- **Location:** `text/bench/main.odin:135, 277`
- **Detail:**
  1. `parse_args` (`main.odin:135`) rejects `v <= 0` for all options, which disallows `--quads 0`, `--draws 0`, or `--warmup 0` when isolating empty-group overhead.
  2. `main.odin:277` prints `len(quads)` and `len(draws)` as `inputs:` rather than computing visible quad/draw counts as noted in `composite-design.md:191-192` (for the built-in generator all quads and draws are visible, so the printed numbers coincide for default scenes).

## Summary of Audited Areas

| Area | Status | Notes |
| --- | --- | --- |
| Borrowed-encoder quad loop (`metal/renderer.odin`) | Pass | Clean `emit_quads` extraction, 127-record batch with `= ---`, zero duplication; minor nil-guard/empty-slice note (Finding 2) |
| Shared sprite preflight & emitter (`text/painter.odin`) | Pass | `preflight_draws` + `emit_sprites` shared cleanly; standalone `encode` behavior preserved |
| Fused composite encoder (`text/composite.odin`) | Minor revision | Single pass/encoder, LIFO `defer endEncoding`, zero heap/wait, nil-encoder rollback; add `renderTargetWidth`/`Height`/`ArrayLength`/`rasterizationRateMap` prevalidation (Finding 1) |
| Formal proof (`text/Composite.lean`) | Pass | Faithful model of order, two-pass fold equivalence, and half-open scissor/clipping; verified (`exit=0`, 30 theorems, clean axiom audit) |
| Differential & atomicity GPU tests (`text/composite_test.odin`, `text/gpu_test.odin`) | Pass (minor gap) | 59/59 `text` tests and 19/19 `metal` tests pass on Apple M4 (`-vet`, zero leaks, byte-exact 1x/2x parity); add single-GPU attachment/sample-count rejection tests (Finding 3) |
| Offscreen A/B benchmark (`text/bench/main.odin`) | Pass | Builds with `-vet -o:speed`, alternating AB/BA pairs with warmup and GPU/CPU timings; measured real M4 speedup; minor CLI/label polish (Finding 4) |
| Docs (`composite-design.md`, `composite-implementation.md`, `composite-tests.md`) | Update pending | Coordinator to fill executed check statuses, log paths, and benchmark results in `composite-tests.md` (Finding 3) |
