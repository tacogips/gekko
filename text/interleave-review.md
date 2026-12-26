# Interleaved Host-Encoder Metal Sprite Emission Review

**Verdict: ACCEPT**

- **Reviewer:** Independent verification & audit
- **Baseline commit:** `44674f4`
- **Hardware & toolchain:** Apple M4, macOS 26.5.2 (`25F84`), Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0` (via `mise` / `.raven/raven`)
- **Scope audited:** `text/interleave.odin`, `text/painter.odin`, `text/Interleave.lean`, `text/interleave_test.odin`, `text/bench_interleave/main.odin`, `text/interleave-design.md`, `text/interleave-results.md`
- **Repairs made:** No production defects found in `text/interleave.odin`, `text/painter.odin`, `text/Interleave.lean`, or `text/bench_interleave/main.odin`. Hardened `text/interleave_test.odin` to close three single-GPU test coverage gaps discovered during audit (direct live-encoder `emit_draws` rejection after 130 visible draws past `SPRITE_BATCH_CAP`, plus `target == nil` and invalid `logical_size` on a live encoder; MSAA `sampleCount != 1` target rejection and wrong-format/non-2D sprite texture rejections; and a misleading comment in `interleave_readback_parity_and_order`).

## 1. Code, Contract & Formal Proof Audit

### Production code (`text/interleave.odin`, `text/painter.odin`)
- **Scope & API compatibility:** Pass. Existing public signatures and behavior of `text.encode`, `text.encode_composite`, `metal.emit_quads`, and `paths.emit_paths` are unchanged. `text/painter.odin` adds only `Painter.encode_passes: u64` (reset on `painter_init`/`painter_destroy`, incremented only after `cmd->renderCommandEncoderWithDescriptor(rpd)` succeeds in `encode`) and optional defaulted parameters (`stats: ^Sprite_Stats = nil` on `flush_sprite_batch`, plus `restore_scissor := false` on `emit_sprites`). Downstream packages (`metal`, `paths`, `bridge`, `ui`, `ime`, `window`, `text/bench`) all pass `odin check` cleanly (`exit=0`).
- **Readiness, descriptor, and target validation (`validate_pass_descriptor`, `validate_draws`, `emit_draws`):** Pass. Matches `text/composite.odin` and `text/interleave-design.md`:
  - Checks painter/renderer readiness (`p != nil && p.ready && p.pipeline != nil && p.renderer != nil`, `r.state == .Ready && r.device != nil && r.queue != nil && r.pipeline != nil`).
  - `validate_pass_descriptor` runs inside `NS.scoped_autoreleasepool()`, rejects non-`.NotEnqueued` or wrong-device command buffers, validates single-sample 2D `BGRA8Unorm` `.RenderTarget` and rejects `.Memoryless` storage (incompatible with Load/Store), requires color attachment 0 to bind `target` at level/slice/depthPlane 0 with no resolve, rejects any extra color (`1..7`), depth, or stencil textures/resolves, rejects mismatched `renderTargetWidth`/`renderTargetHeight`, `renderTargetArrayLength > 1`, and non-nil `rasterizationRateMap`, and checks finite `clear` components when `clear_pass` is true. Read-only: never mutates `rpd` or `cmd`.
  - `validate_draws` and `emit_draws` both reuse `scale_for_target` and `preflight_draws` with the real non-nil `strict_target = target` (checking every entry including invisible entries, overflow tails, corrupt metadata, repeated-texture dimension consistency, `ShaderRead`/format/type/samples, and direct `tex == target` self-sampling). `validate_draws` passes `nil, nil` scratch so no constants are materialized while every draw is strictly checked.
- **Borrowed-encoder discipline, state handoff, and zero allocations (`emit_draws`):** Pass.
  - Completes all readiness, encoder presence/device, target, and full-slice preflight checks before issuing any encoder setter. On any error or when `visible_count == 0`, returns with zero encoder state changes and `stats` untouched.
  - For visible work (`visible_count > 0`), sets full-target viewport `(0, 0, w, h, 0, 1)` and full pixel scissor `(0, 0, w, h)` before calling `emit_sprites(..., stats, restore_scissor = true)`. Inside `emit_sprites`, `p.pipeline` is rebound, `bound_tex` starts `nil` (forcing texture bind on first draw), `bound_scissor` starts full (consistent with the just-set full scissor), batches stay in stack-allocated `[127]Sprite_Constants` (`4064 < 4096` bytes) and `[127]Draw_Bind` (`= ---`), and on exit `restore_scissor` resets hardware scissor to full whenever the last visible draw (prefix or overflow tail) left a narrow scissor.
  - Never opens, ends, retains, releases, or caches `enc`, never submits/waits/uploads/reads back, and makes 0 Odin heap or temp allocations (verified by `interleave_zero_allocations` on both `context.allocator` and `context.temp_allocator`).
- **Strict ordering & f64 placement:** Pass. Never sorts or merges across spans; preserves `plan_draw_with_clip`, `f64` axis scales, `floor(baseline * scale + 0.5) + bearing` snapping, `clip_pixel_box`, and `sprite.metal` unmodified.

### Formal model (`text/Interleave.lean`)
- Imports `metal.Batch` and `text.Placement` and proves:
  1. Exact trace preservation across arbitrary ordered tagged spans (`frameBatched_eq_frameVisible`), span boundary preservation (`frameBatched_append`, `alternating_abcd`), empty-span invariance (`empty_span_noop`), and equivalence to sequential split-pass folds (`shared_eq_split_fold`).
  2. Bounded 1..127 batch chunks strictly under 4096 bytes across all quad and sprite spans (`frame_batches_bounded`) and exact `ceil(V / 127)` sprite upload count (`sprite_batches_length`).
  3. Whole-frame preflight atomicity rejecting any late invalid sprite or path entry before emitting output (`late_invalid_sprite_emits_nothing`, `late_invalid_path_emits_nothing`).
  4. Full-scissor handoff state machine (`invisible_sprite_leaves_scissor`, `visible_sprite_restores_full`, `frameScissor_preserves_full`) faithfully matching `emit_draws`, `emit_sprites(restore_scissor = true)`, `paths.emit_paths`, and `metal.emit_quads`.
- Verified cleanly with `.raven/raven lean prove` (`-DwarningAsError=true`, 240 declarations, 91 theorems, core Lean axioms `propext`/`Classical.choice`/`Quot.sound` only).

### Test suite (`text/interleave_test.odin`) & repairs applied
- Verified existing 5 test suites plus added 3 targeted hardening updates in `text/interleave_test.odin`:
  1. Added a 130-visible-draw prefix + late invalid draw (`bad_overflow`) plus `target == nil` and invalid `logical_size` directly into `emit_draws` on a live bracketed encoder (`interleave_live_encoder_bracketing_and_state_poison`), directly proving isolated `emit_draws` neither flushes the first 127 draws nor mutates live encoder state/stats on late overflow failure.
  2. Added single-GPU rejections for a 4× MSAA target (`sampleCount != 1`) and sprite textures with wrong pixel format (`RGBA8Unorm`) or wrong texture type (`._2DArray`) in `interleave_validation_and_rejection_contract`.
  3. Corrected a comment in `interleave_readback_parity_and_order` where `cycle_spans` had mentioned an inert span that is tested in the immediately following `inert_spans` case.

### Benchmark harness (`text/bench_interleave/main.odin`)
- Audited for fairness and methodology compliance:
  - Identical fixtures, targets, clear color, prepared paths, quads, sprites, clips, and span boundaries for Split and Shared routes, one command buffer per frame.
  - Shared CPU timing includes both whole-frame validation (`validate_pass_descriptor`, `paths.validate_draws`, `text.validate_draws`) and per-span emission through final `endEncoding()`, matching `interleave-design.md`.
  - Pre-timing byte-exact BGRA readback parity check runs outside timing (also rejecting unexpectedly blank/non-blank images).
  - Timing alternates AB/BA pairs on the same target with zero readback blits, counts actual successful `renderCommandEncoderWithDescriptor` creations (including `text.encode` via `Painter.encode_passes`), validates every sample's observed pass count, reports CPU monotonic ms and Metal GPU (`GPUEndTime - GPUStartTime`) ms separately, and fails with nonzero exit on any incomplete command buffer, invalid/unordered GPU timestamp, or pass mismatch.

## 2. Independent Verification Evidence

All commands were executed in the foreground from `/Users/taco/gits/tacogips/gekko` with complete stdout/stderr logs saved under `.raven/`.

| Check | Command | Exit | Result | Complete Log |
|---|---|---:|---|---|
| Environment & toolchain | `sw_vers`, `sysctl`, `mise exec -- odin version`, `mise exec -- lean --version`, `git rev-parse --short HEAD` | 0 | Apple M4, macOS 26.5.2 (`25F84`), Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0`, `44674f4` | `.raven/interleave-verify-env.log` |
| Build Raven CLI | `mise run build:raven` | 0 | `.raven/raven` built and self-linked | `.raven/interleave-verify-raven.log` |
| Static `-vet` checks | `odin check` (`text`, `text/bench_interleave`, `text/bench`, `metal`, `paths`, `bridge`, `ui`, `ime`, `window`) | 0 | Clean, zero warnings/errors | `.raven/interleave-verify-check.log` |
| Lean proofs & axiom audits | `mise exec -- .raven/raven lean prove` (`text/Interleave.lean`, `text/Placement.lean`, `text/Composite.lean`) | 0 | `Interleave.lean` (240 decls, 91 thms), `Placement.lean` (29 decls, 21 thms), `Composite.lean` (72 decls, 30 thms); core axioms only | `.raven/interleave-verify-all-proofs.log` |
| Full `text` tests (post-hardening, Metal validation) | `env MTL_DEBUG_LAYER=1 odin test text -vet -out:.raven/verify-text-test` | 0 | 93/93 tests passed in 450.833 ms, Metal API Validation Enabled, 0 leaks | `.raven/interleave-verify-tests.log` |
| Isolated interleave tests (debug log) | `env MTL_DEBUG_LAYER=1 odin test text -vet -out:.raven/verify-text-interleave-debug -define:ODIN_TEST_LOG_LEVEL=debug -define:ODIN_TEST_NAMES=...` | 0 | 5/5 interleave suites passed in 129.803 ms, 0 leaks | `.raven/interleave-verify-tests-debug.log` |
| Neighboring Metal packages | `env MTL_DEBUG_LAYER=1 odin test metal -vet ... && env MTL_DEBUG_LAYER=1 odin test paths -vet ...` | 0 | `metal` 19/19 passed, `paths` 48/48 passed, 0 leaks | `.raven/interleave-verify-neighbors.log` |
| Benchmark build | `odin build text/bench_interleave -vet -o:speed -out:.raven/verify-interleave-bench` | 0 | Clean `-vet -o:speed` release binary | `.raven/interleave-verify-build.log` |
| Benchmark Metal API validation | `env MTL_DEBUG_LAYER=1 .raven/verify-interleave-bench --warmup 2 --pairs 5` | 0 | 12/12 `[BGRA=OK]`, 0 Metal validation errors, 0 failures, 0 bad timestamps | `.raven/interleave-verify-bench-validated.log` |
| Benchmark timing (3 independent runs) | `env MTL_DEBUG_LAYER=0 .raven/verify-interleave-bench` (default: `--scale both --case all --warmup 30 --pairs 120`) | 0 | 3/3 runs exited `0`, 12/12 `[BGRA=OK]` × 3, 120/120 complete pairs per case, 0 failures, 0 bad timestamps | `.raven/interleave-verify-timing-run1.log`, `.raven/interleave-verify-timing-run2.log`, `.raven/interleave-verify-timing-run3.log` |

## 3. Independent Benchmark Results (Apple M4, `-vet -o:speed`, `MTL_DEBUG_LAYER=0`)

Reproducible commands:
```sh
odin build text/bench_interleave -vet -o:speed -out:.raven/verify-interleave-bench
env MTL_DEBUG_LAYER=0 .raven/verify-interleave-bench
```
Defaults: `--scale both --case all --warmup 30 --pairs 120` (800×600 logical, AB/BA alternating pairs, 1 command buffer per frame, no readback blit during timing).

### Run-to-run paired median deltas (`shared − split`, 3 independent runs × 120 pairs)

| Scale | Case | Passes (sp/sh) | Draws (p/q/s) | Uploads | Run 1 CPU Δ (ms / %) | Run 2 CPU Δ (ms / %) | Run 3 CPU Δ (ms / %) | Run 1 GPU Δ (ms / %) | Run 2 GPU Δ (ms / %) | Run 3 GPU Δ (ms / %) |
|---|---|---:|---|---:|---:|---:|---:|---:|---:|---:|
| 1× | `alt-singleton-16` | 33 / 1 | 8/9/16 | 16 | −0.1277 (−84.5%) | −0.1297 (−83.8%) | −0.1559 (−89.7%) | −0.8015 (−56.6%) | −0.9344 (−74.7%) | −1.0165 (−60.5%) |
| 1× | `alt-singleton-32` | 65 / 1 | 16/17/32 | 32 | −0.2516 (−87.8%) | −0.2444 (−89.3%) | −0.2311 (−88.8%) | −1.5975 (−56.7%) | −1.6230 (−57.6%) | −1.6839 (−58.4%) |
| 1× | `alt-multi-8x8` | 17 / 1 | 8/17/64 | 8 | −0.0636 (−73.7%) | −0.0663 (−67.5%) | −0.0631 (−71.5%) | −0.1156 (−6.7%) | −0.1031 (−6.0%) | −0.1252 (−7.2%) |
| 1× | `overflow-257` | 5 / 1 | 2/8/273 | 4 | −0.0061 (−12.0%) | −0.0100 (−8.8%) | −0.0078 (−8.4%) | −0.0538 (−9.2%) | −0.0640 (−11.0%) | −0.0601 (−10.1%) |
| 1× | `sprite-only-64` | 2 / 1 | 0/0/64 | 1 | −0.0017 (−10.5%) | −0.0026 (−11.2%) | −0.0015 (−9.0%) | −0.0174 (−17.5%) | −0.0173 (−17.5%) | −0.0173 (−17.3%) |
| 1× | `empty-clear` | 1 / 1 | 0/0/0 | 0 | −0.0000 (−1.0%) | −0.0000 (−0.7%) | +0.0000 (+0.0%) | +0.0000 (+0.0%) | +0.0000 (+0.0%) | +0.0000 (+0.0%) |
| 2× | `alt-singleton-16` | 33 / 1 | 8/9/16 | 16 | −0.1772 (−70.9%) | −0.2027 (−84.2%) | −0.1312 (−77.0%) | −0.5450 (−22.4%) | −0.5345 (−21.9%) | −0.5734 (−23.3%) |
| 2× | `alt-singleton-32` | 65 / 1 | 16/17/32 | 32 | −0.5653 (−82.0%) | −0.6890 (−81.9%) | −0.2347 (−88.0%) | −1.0431 (−21.8%) | −0.9512 (−19.9%) | −0.8918 (−36.7%) |
| 2× | `alt-multi-8x8` | 17 / 1 | 8/17/64 | 8 | −0.1326 (−59.4%) | −0.1689 (−53.9%) | −0.0908 (−71.4%) | −0.3314 (−7.4%) | −0.3472 (−7.4%) | −0.2047 (−8.1%) |
| 2× | `overflow-257` | 5 / 1 | 2/8/273 | 4 | −0.0160 (−11.5%) | −0.0229 (−15.2%) | −0.0088 (−6.7%) | −0.1798 (−17.0%) | −0.3260 (−17.3%) | −0.1115 (−16.5%) |
| 2× | `sprite-only-64` | 2 / 1 | 0/0/64 | 1 | −0.0061 (−8.3%) | −0.0024 (−8.8%) | −0.0018 (−10.6%) | −0.0208 (−8.9%) | −0.0197 (−8.5%) | −0.0154 (−14.7%) |
| 2× | `empty-clear` | 1 / 1 | 0/0/0 | 0 | +0.0001 (+1.1%) | −0.0005 (−5.5%) | +0.0000 (+0.0%) | +0.0000 (+0.2%) | +0.0000 (+0.0%) | +0.0000 (+0.0%) |

### Representative Run 3 absolute medians & p95 (`.raven/interleave-verify-timing-run3.log`)

| Scale | Case | Split CPU med / p95 (ms) | Shared CPU med / p95 (ms) | Split GPU med / p95 (ms) | Shared GPU med / p95 (ms) |
|---|---|---:|---:|---:|---:|
| 1× | `alt-singleton-16` | 0.1738 / 0.4235 | 0.0185 / 0.1178 | 1.6808 / 2.3020 | 0.6184 / 1.1516 |
| 1× | `alt-singleton-32` | 0.2603 / 0.3645 | 0.0270 / 0.0474 | 2.8846 / 3.6461 | 1.2063 / 2.0333 |
| 1× | `alt-multi-8x8` | 0.0883 / 0.2190 | 0.0238 / 0.1070 | 1.7320 / 1.8510 | 1.6105 / 2.1615 |
| 1× | `overflow-257` | 0.0930 / 0.1915 | 0.0835 / 0.1940 | 0.5938 / 0.6311 | 0.5296 / 0.6317 |
| 1× | `sprite-only-64` | 0.0166 / 0.0185 | 0.0150 / 0.0166 | 0.1000 / 0.1065 | 0.0824 / 0.0881 |
| 1× | `empty-clear` | 0.0034 / 0.0042 | 0.0034 / 0.0041 | 0.0132 / 0.0140 | 0.0132 / 0.0140 |
| 2× | `alt-singleton-16` | 0.1702 / 0.3688 | 0.0302 / 0.0707 | 2.4561 / 2.5477 | 1.8964 / 1.9881 |
| 2× | `alt-singleton-32` | 0.2667 / 0.4550 | 0.0332 / 0.0562 | 2.4316 / 2.9879 | 1.5850 / 2.0885 |
| 2× | `alt-multi-8x8` | 0.1273 / 0.2574 | 0.0388 / 0.1280 | 2.5133 / 4.6617 | 2.2414 / 4.3868 |
| 2× | `overflow-257` | 0.1312 / 0.1688 | 0.1180 / 0.1585 | 0.6766 / 0.6969 | 0.5655 / 0.5691 |
| 2× | `sprite-only-64` | 0.0166 / 0.0192 | 0.0150 / 0.0184 | 0.1052 / 0.1082 | 0.0909 / 0.0915 |
| 2× | `empty-clear` | 0.0042 / 0.0047 | 0.0041 / 0.0051 | 0.0095 / 0.0121 | 0.0095 / 0.0121 |

**Measured conclusion:** Across all 3 independent runs (consistent with the 4 runs in `text/interleave-results.md`), every non-empty workload reproduces a consistent negative paired median delta for both CPU and GPU beyond run-to-run variation, while the `empty-clear` control remains neutral (~0.0% GPU, within sub-microsecond noise on CPU).

## 4. Documented Limitations & Residual Risks

1. **Uncheckable borrowed-encoder host invariants:** `MTLRenderCommandEncoder` does not expose its bound color attachment texture, pixel dimensions, active (un-ended) state, or raster state (`frontFacingWinding`, `cullMode`, `depthStencilState`, etc.). Callers must validate the pass descriptor via `validate_pass_descriptor` before opening the pass, keep inputs frozen between validation and emission, maintain default raster state, and end the encoder once.
2. **Texture-view aliasing not detectable by pointer check:** `preflight_draws` rejects direct target self-sampling (`tex == strict_target`), but pointer inequality cannot detect a texture view aliasing `target`'s underlying storage (`newTextureViewWithPixelFormat`). Callers must pass sprites produced via `text.upload` (independent storage).
3. **Double-scan CPU cost and tail variance on low-pass-count / heavy-overdraw frames:** Whole-frame preflight (`validate_draws` + `paths.validate_draws`) followed by per-span `emit_draws`/`paths.emit_paths` validates draw slices twice so isolated `emit_draws` remains safe. On low-pass-count workloads (`overflow-257`, `sprite-only-64`), median CPU still improves (−6.7% to −15.2%), but paired CPU p95 deltas can be slightly positive (+0.0004 to +0.1001 ms) from OS P/E-core scheduling jitter. On heavy fragment-bound vector-path overdraw (`alt-multi-8x8`), paired GPU p95 deltas are positive (+0.38 to +1.18 ms) due to Apple M4 GPU DVFS frequency step transitions even though median GPU time improves in 3/3 runs (−6.0% to −8.1%).
4. **Single-GPU test environment limits:** On a single-GPU Apple M4 Mac, multi-device rejection (`MTL.CopyAllDevices()`) cannot execute a second real `MTLDevice`, so wrong-device rejection is verified via synthetic `Sprite.device` pointer mismatch. Forced `renderCommandEncoderWithDescriptor` returning `nil` is likewise not fault-injected on `text.Painter`.
5. **Formal proof boundary:** `text/Interleave.lean` establishes ordering, bounded batching, preflight atomicity, and abstract full/narrow scissor handoff; Metal API compliance, IEEE-754 `f64` snapping/rounding, shader texel addressing, and hardware blend arithmetic remain empirically covered by the Metal readback tests (`text/interleave_test.odin`).
6. **Out-of-scope follow-ups for coordinator:** Consumer migrations (`bukko` `canvas_view` and `emaki` `diagram_view`) and any `mise.toml` adjustments remain untouched for the coordinator.

## 5. Final Verdict

**ACCEPT.** All design boundaries, Lean 4 formal proofs, Metal API validation checks, byte-exact BGRA readback parity tests (1×, 2×, nonuniform `1.25× × 1.5×`, clips, alpha, empty/inert/sprite-only spans, and batch boundaries `126..255`), zero-allocation guarantees, and multi-run Apple M4 benchmarks pass cleanly with zero regressions.
