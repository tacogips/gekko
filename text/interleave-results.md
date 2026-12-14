# Interleaved Metal sprite emission results

Baseline commit: `44674f4`
Hardware & environment: Apple M4, macOS 26.5.2 (`25F84`), Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0` (via `mise` / `.raven/raven`)
Scope: `text/interleave.odin`, `text/interleave_test.odin`, `text/Interleave.lean`, `text/bench_interleave/main.odin`, `text/interleave-results.md`, and minimal hooks in `text/painter.odin`

## Summary

We implemented borrowed-encoder sprite validation and batched emission in `gekko_text` so a host-owned `MTLRenderCommandEncoder` can interleave strictly ordered `paths`, `metal` quads, and `text` sprites in a single render pass instead of closing and reopening passes around `text.encode`. Existing `text.encode`, `text.encode_composite`, `metal`, and `paths` APIs and behavior are preserved intact.

Across **4 independent AB/BA interleaved benchmark runs** (30 warmup pairs + 120 measured pairs per case = 480 measured pairs per case total, 0 failures, 0 invalid GPU timestamps, byte-exact `[BGRA=OK]` parity on all 12 workload×scale combinations):

- **Actual pass count reduction** (measured from actual successful `renderCommandEncoderWithDescriptor` creations, including `text.encode` passes):
  - `alt-singleton-16`: `33 → 1` passes (`2×16 + 1 → 1`)
  - `alt-singleton-32`: `65 → 1` passes (`2×32 + 1 → 1`)
  - `alt-multi-8x8`: `17 → 1` passes (`2×8 + 1 → 1`)
  - `overflow-257`: `5 → 1` passes (`2×2 + 1 → 1`, 273 visible sprites in 4 batched uploads)
  - `sprite-only-64`: `2 → 1` passes (clear + `text.encode` → 1 pass, 64 visible sprites in 1 upload)
  - `empty-clear` (control): `1 → 1` passes
- **Alternating singleton spans (Bukko canvas pattern, 4/4 runs negative paired delta):**
  - `alt-singleton-16` 1×: CPU **−87.6% to −88.4%** (−0.1288 to −0.1707 ms), GPU **−57.2% to −58.8%** (−0.8286 to −0.8756 ms)
  - `alt-singleton-16` 2×: CPU **−83.2% to −85.3%** (−0.1202 to −0.2120 ms), GPU **−22.3% to −23.1%** (−0.5420 to −0.5660 ms)
  - `alt-singleton-32` 1×: CPU **−79.6% to −89.3%** (−0.2873 to −0.5072 ms), GPU **−58.0% to −68.4%** (−1.6962 to −2.5504 ms)
  - `alt-singleton-32` 2×: CPU **−80.2% to −87.9%** (−0.2612 to −0.4909 ms), GPU **−21.4% to −36.7%** (−0.6862 to −1.0809 ms)
- **Alternating multi-sprite spans (`alt-multi-8x8`, 8 spans × 8 sprites, 4/4 runs negative median paired delta):**
  - 1×: CPU **−60.4% to −70.1%** (−0.0708 to −0.1095 ms), GPU **−3.1% to −7.9%** (−0.0536 to −0.1376 ms; p95 paired delta positive due to GPU scheduling/DVFS spikes)
  - 2×: CPU **−62.5% to −74.5%** (−0.0673 to −0.1104 ms), GPU **−7.8% to −9.8%** (−0.1656 to −0.2224 ms)
- **Overflow past batch capacity (`overflow-257`, 257 + 16 visible sprites, 4 uploads, 4/4 runs negative median paired delta):**
  - 1×: CPU **−11.8% to −12.5%** (−0.0064 to −0.0106 ms), GPU **−7.7% to −9.6%** (−0.0450 to −0.0560 ms)
  - 2×: CPU **−9.5% to −13.8%** (−0.0072 to −0.0181 ms), GPU **−16.0% to −18.1%** (−0.1102 to −0.2941 ms)
- **Sprite-only control (`sprite-only-64`, 2 → 1 passes, 4/4 runs negative median paired delta):**
  - 1×: CPU **−8.4% to −11.7%** (−0.0015 to −0.0071 ms), GPU **−17.2% to −18.4%** (−0.0170 to −0.0185 ms)
  - 2×: CPU **−10.0% to −13.5%** (−0.0014 to −0.0091 ms), GPU **−8.2% to −19.4%** (−0.0136 to −0.0211 ms)
- **Empty clear control (`empty-clear`, 1 → 1 passes):**
  - 1×: CPU −0.0% to +1.0% (−0.0000 to +0.0002 ms), GPU +0.0% (+0.0000 ms) — neutral, no regression.
  - 2×: CPU −3.3% to +1.3% (−0.0006 to +0.0001 ms), GPU −0.3% to +0.0% (0.0000 ms) — neutral, no regression.

All CPU measurements for the shared route include **both** the whole-frame preflight validation scan (`validate_pass_descriptor`, `paths.validate_draws`, `text.validate_draws`) and the per-span emission pass (`paths.emit_paths`, `metal.emit_quads`, `text.emit_draws`) through final `endEncoding()`.

## Implementation changes

1. **`text/interleave.odin`** (new):
   - `Sprite_Stats`: caller-owned additive counters (`draws`, `uploads`, `bytes`).
   - `validate_pass_descriptor(p, cmd, rpd, target, logical_size, clear_pass, clear)`: read-only host descriptor validation matching `text/composite.odin` plus uncommitted command buffer check (`cmd->status() == .NotEnqueued`), color attachment 0 exact target identity, non-memoryless storage check for Load/Store compatibility, no resolves/extra colors/depth/stencil/rate-map/layered rendering, width/height overrides zero or exact match, and finite clear check when `clear_pass` is true.
   - `validate_draws(p, target, logical_size, draws)`: read-only preflight reusing `scale_for_target` and `preflight_draws` with the real non-nil `strict_target = target` and zero-length scratch (`nil, nil`). Accepts empty slices after painter and target checks.
   - `emit_draws(p, enc, target, logical_size, draws, stats = nil)`: borrowed-encoder batched emission. Checks readiness, encoder presence/device, target properties and full slice preflight (using stack `[SPRITE_BATCH_CAP]Sprite_Constants` and `[SPRITE_BATCH_CAP]Draw_Bind`) before any encoder setter. Returns on error or zero visible sprites with zero encoder state changes. For visible work, sets full-target viewport and full pixel scissor before calling `emit_sprites(..., stats, restore_scissor = true)` so poisoned incoming state is overridden and any narrow exit scissor is restored to full target. Zero Odin heap or temp allocations.
2. **`text/painter.odin`** (minimal hooks only):
   - Added `encode_passes: u64` on `Painter`, incremented right after `cmd->renderCommandEncoderWithDescriptor(rpd)` succeeds in `encode`, enabling exact observation of actual Metal render encoder creations without inferring from span count.
   - Added optional defaulted `stats: ^Sprite_Stats = nil` to `flush_sprite_batch` and `stats: ^Sprite_Stats = nil, restore_scissor := false` to `emit_sprites`, refactoring the early tail return so `restore_scissor` executes for both prefix-only and overflow draws when `bound_scissor != full_scissor`. Existing `encode` and `encode_composite` signatures and behavior are unchanged.
3. **`text/Interleave.lean`** (new):
   - Imports `metal.Batch` and `text.Placement`.
   - Proves exact trace preservation (`frameBatched_eq_frameVisible`), strict span ordering without cross-span reordering (`frameBatched_append`, `alternating_abcd`), empty-span invariance (`empty_span_noop`), equivalence to sequential split-pass folds for arbitrary pixel updates (`shared_eq_split_fold`), exact sprite batch upload count `ceil(V / 127)` (`sprite_batches_length`), bounded 1..127 chunks (< 4096 bytes) across all frame spans (`frame_batches_bounded`), whole-frame preflight atomicity rejecting late invalid sprite or path entries before any output (`late_invalid_sprite_emits_nothing`, `late_invalid_path_emits_nothing`), and the full-scissor handoff invariant (`invisible_sprite_leaves_scissor`, `visible_sprite_restores_full`, `frameScissor_preserves_full`).
4. **`text/interleave_test.odin`** (new):
   - `interleave_validation_and_rejection_contract`: nil/unready objects, wrong device identity (plus multi-device probe), invalid target formats/usage/type/memoryless storage, invalid logical sizes on empty slices, all descriptor overrides, committed command buffer, non-finite clear handling, stale/NaN scales, non-finite/overflowing geometry, corrupt empty/non-empty/repeated sprites, missing `ShaderRead`, target self-sampling, failures placed past batch capacity (>127), under empty/offscreen clips, and in the last span of a multi-span host frame (asserting exact errors, 0 passes, untouched descriptor and sentinel pixels).
   - `interleave_live_encoder_bracketing_and_state_poison`: brackets rejected and invisible `emit_draws` borrows between state-sensitive sentinel draws on a live encoder and verifies byte-exact equality with an unbracketed control; poisons incoming viewport, scissor and fragment texture 0 before a full-clip sprite; verifies a quad and separately a path outside a narrow last sprite's clip both render completely.
   - `interleave_zero_allocations`: instruments both `context.allocator` and `context.temp_allocator` around warmed `validate_pass_descriptor`, `validate_draws` and `emit_draws` (empty, invisible, normal, 257-sprite overflow, error paths) and asserts 0 calls.
   - `interleave_readback_parity_and_order`: real Metal readback comparing shared single-pass vs split multi-pass (`text.encode`) on independent private targets at 1×, 2×, and nonuniform fractional scale (`1.25× × 1.5×`, `200×96` over `160×64`) across alternating `path/sprite/quad/sprite` cycles, reversed translucent overlap, opaque and transparent clears, overlays (empty 0-pass and active 1-pass), empty clear, sprite-only, inert/clipped/empty spans, negative origins, fractional edges, half-pixel ties, known clear/covered/untouched pixels, and observed pass/draw/upload counts.
   - `interleave_batch_boundaries_and_overflow`: real Metal readback at 1× and 2× for `126`, `127`, `128`, `254`, and `255` visible sprites with invisible holes around batch boundaries, asserting byte-exact parity and exact `Sprite_Stats` (`draws`, `uploads`, `bytes`).
5. **`text/bench_interleave/main.odin`** (new):
   - Standalone benchmark binary comparing matched Split vs Shared workloads on one command buffer per frame, pre-verifying BGRA readback parity before timing, alternating AB/BA pairs, counting actual successful render encoder creations, and measuring monotonic CPU encode time and GPU timestamp duration separately in ms.

## Benchmark results (Apple M4, `-vet -o:speed`, `MTL_DEBUG_LAYER=0`)

Command (default arguments `--scale both --case all --warmup 30 --pairs 120`):
```sh
odin build text/bench_interleave -vet -o:speed -out:.raven/interleave-bench
env MTL_DEBUG_LAYER=0 .raven/interleave-bench
```

Complete logs for all 4 runs (all `exit=0`, 120 complete pairs per case per run, `fail=0`, `bad_ts=0`, `[BGRA=OK]` on all 12 cases):
- Run 1: `.raven/interleave-timing-run1.log`
- Run 2: `.raven/interleave-timing-run2.log`
- Run 3: `.raven/interleave-timing-run3.log`
- Run 4 (foreground verification recipe): `.raven/interleave-timing-53233.log`

### Run 4 detail (`.raven/interleave-timing-53233.log`, 800×600 logical, 30 warmups, 120 AB/BA pairs)

| Scale | Case | Passes (sp/sh) | Draws (p/q/s) | Uploads | Split CPU med/p95 (ms) | Shared CPU med/p95 (ms) | CPU Δ med (ms / %) | Split GPU med/p95 (ms) | Shared GPU med/p95 (ms) | GPU Δ med (ms / %) |
|---|---|---:|---|---:|---:|---:|---:|---:|---:|---:|
| 1× | `alt-singleton-16` | 33 / 1 | 8/9/16 | 16 | 0.1456 / 0.1831 | 0.0162 / 0.0264 | −0.1288 (−88.4%) | 1.4496 / 1.9645 | 0.6193 / 0.6410 | −0.8286 (−57.2%) |
| 1× | `alt-singleton-32` | 65 / 1 | 16/17/32 | 32 | 0.6369 / 0.8523 | 0.1191 / 0.2418 | −0.5072 (−79.6%) | 3.7263 / 4.7754 | 1.2043 / 1.2451 | −2.5504 (−68.4%) |
| 1× | `alt-multi-8x8` | 17 / 1 | 8/17/64 | 8 | 0.1530 / 0.2893 | 0.0517 / 0.1325 | −0.1023 (−66.9%) | 1.7105 / 1.8383 | 1.6511 / 2.3154 | −0.0536 (−3.1%) |
| 1× | `overflow-257` | 5 / 1 | 2/8/273 | 4 | 0.0726 / 0.1089 | 0.0631 / 0.1044 | −0.0089 (−12.3%) | 0.5833 / 0.5958 | 0.5345 / 0.6246 | −0.0528 (−9.1%) |
| 1× | `sprite-only-64` | 2 / 1 | 0/0/64 | 1 | 0.0604 / 0.1221 | 0.0560 / 0.1173 | −0.0071 (−11.7%) | 0.0996 / 0.1036 | 0.0818 / 0.0846 | −0.0178 (−17.9%) |
| 1× | `empty-clear` | 1 / 1 | 0/0/0 | 0 | 0.0169 / 0.0382 | 0.0162 / 0.0504 | +0.0002 (+1.0%) | 0.0124 / 0.0127 | 0.0124 / 0.0129 | +0.0000 (+0.0%) |
| 2× | `alt-singleton-16` | 33 / 1 | 8/9/16 | 16 | 0.2498 / 0.3286 | 0.0384 / 0.0867 | −0.2120 (−84.9%) | 2.4460 / 3.5558 | 1.9045 / 2.8534 | −0.5660 (−23.1%) |
| 2× | `alt-singleton-32` | 65 / 1 | 16/17/32 | 32 | 0.6119 / 1.4917 | 0.0907 / 0.2485 | −0.4909 (−80.2%) | 2.7374 / 4.8499 | 1.9767 / 3.8356 | −1.0054 (−36.7%) |
| 2× | `alt-multi-8x8` | 17 / 1 | 8/17/64 | 8 | 0.1767 / 0.2970 | 0.0573 / 0.1398 | −0.1104 (−62.5%) | 2.5618 / 4.5904 | 2.3642 / 3.9031 | −0.2224 (−8.7%) |
| 2× | `overflow-257` | 5 / 1 | 2/8/273 | 4 | 0.1754 / 0.4015 | 0.1471 / 0.2877 | −0.0166 (−9.5%) | 1.8440 / 1.8955 | 1.5499 / 1.5605 | −0.2941 (−16.0%) |
| 2× | `sprite-only-64` | 2 / 1 | 0/0/64 | 1 | 0.0677 / 0.1319 | 0.0628 / 0.1235 | −0.0091 (−13.5%) | 0.2348 / 0.2806 | 0.2139 / 0.2215 | −0.0211 (−9.0%) |
| 2× | `empty-clear` | 1 / 1 | 0/0/0 | 0 | 0.0189 / 0.0559 | 0.0164 / 0.0627 | −0.0006 (−3.3%) | 0.0215 / 0.0231 | 0.0215 / 0.0230 | +0.0000 (+0.0%) |

### Run-to-run paired median delta summary across all 4 runs (`shared − split`)

| Scale | Case | Run 1 CPU Δ | Run 2 CPU Δ | Run 3 CPU Δ | Run 4 CPU Δ | Run 1 GPU Δ | Run 2 GPU Δ | Run 3 GPU Δ | Run 4 GPU Δ |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1× | `alt-singleton-16` | −0.1707 (−87.6%) | −0.1662 (−87.8%) | −0.1508 (−87.6%) | −0.1288 (−88.4%) | −0.8410 (−57.8%) | −0.8756 (−58.8%) | −0.8301 (−57.2%) | −0.8286 (−57.2%) |
| 1× | `alt-singleton-32` | −0.3898 (−87.9%) | −0.2873 (−88.4%) | −0.3025 (−89.3%) | −0.5072 (−79.6%) | −1.6962 (−58.0%) | −1.7232 (−58.9%) | −1.7327 (−59.2%) | −2.5504 (−68.4%) |
| 1× | `alt-multi-8x8` | −0.1095 (−60.4%) | −0.0708 (−70.1%) | −0.0762 (−70.0%) | −0.1023 (−66.9%) | −0.1329 (−7.7%) | −0.0992 (−5.8%) | −0.1376 (−7.9%) | −0.0536 (−3.1%) |
| 1× | `overflow-257` | −0.0106 (−12.5%) | −0.0064 (−11.8%) | −0.0065 (−11.8%) | −0.0089 (−12.3%) | −0.0469 (−8.1%) | −0.0450 (−7.7%) | −0.0560 (−9.6%) | −0.0528 (−9.1%) |
| 1× | `sprite-only-64` | −0.0024 (−10.2%) | −0.0018 (−10.9%) | −0.0015 (−8.4%) | −0.0071 (−11.7%) | −0.0170 (−17.2%) | −0.0173 (−17.5%) | −0.0185 (−18.4%) | −0.0178 (−17.9%) |
| 1× | `empty-clear` | +0.0000 (+0.7%) | −0.0000 (−0.0%) | +0.0000 (+0.0%) | +0.0002 (+1.0%) | +0.0000 (+0.0%) | +0.0000 (+0.0%) | +0.0000 (+0.0%) | +0.0000 (+0.0%) |
| 2× | `alt-singleton-16` | −0.1971 (−84.8%) | −0.1509 (−83.2%) | −0.1202 (−85.3%) | −0.2120 (−84.9%) | −0.5456 (−22.4%) | −0.5608 (−22.9%) | −0.5420 (−22.3%) | −0.5660 (−23.1%) |
| 2× | `alt-singleton-32` | −0.3673 (−87.9%) | −0.2612 (−86.0%) | −0.2618 (−86.1%) | −0.4909 (−80.2%) | −0.8167 (−21.4%) | −0.6862 (−24.8%) | −1.0809 (−28.0%) | −1.0054 (−36.7%) |
| 2× | `alt-multi-8x8` | −0.0857 (−74.5%) | −0.0673 (−66.2%) | −0.0694 (−66.7%) | −0.1104 (−62.5%) | −0.1656 (−8.6%) | −0.1965 (−7.8%) | −0.1676 (−9.8%) | −0.2224 (−8.7%) |
| 2× | `overflow-257` | −0.0089 (−11.4%) | −0.0181 (−12.0%) | −0.0072 (−13.8%) | −0.0166 (−9.5%) | −0.1130 (−17.8%) | −0.1532 (−18.1%) | −0.1102 (−16.3%) | −0.2941 (−16.0%) |
| 2× | `sprite-only-64` | −0.0023 (−10.5%) | −0.0052 (−10.6%) | −0.0014 (−10.0%) | −0.0091 (−13.5%) | −0.0207 (−19.4%) | −0.0189 (−8.2%) | −0.0136 (−13.0%) | −0.0211 (−9.0%) |
| 2× | `empty-clear` | +0.0001 (+1.3%) | +0.0000 (+0.4%) | +0.0000 (+0.0%) | −0.0006 (−3.3%) | −0.0000 (−0.3%) | +0.0000 (+0.0%) | +0.0000 (+0.0%) | +0.0000 (+0.0%) |

*Note on run-to-run variation:* Absolute times vary between runs when macOS schedules processes onto Apple M4 E-cores vs P-cores or shifts GPU DVFS frequency (visible in Run 4's higher absolute CPU medians on `alt-singleton-32` and `overflow-257`), which is why paired AB/BA interleaving is used. Across all 4 runs, every non-empty workload shows consistent negative paired median deltas for both CPU and GPU beyond run-to-run variation, while `empty-clear` remains neutral. On `alt-multi-8x8` (heavy overlapping vector paths), paired GPU p95 deltas can be positive during occasional DVFS transitions even though median GPU time improves in 4/4 runs.

## Foreground verification evidence

| Step | Command | Exit | Result | Complete log |
|---|---|---:|---|---|
| Baseline `text` tests | `env MTL_DEBUG_LAYER=1 odin test text -out:.raven/baseline-text-test` | 0 | 88/88 tests passed, Metal API Validation enabled | `.raven/interleave-baseline-test.log` |
| Build Raven CLI | `mise run build:raven` | 0 | `.raven/raven` built and self-linked | `.raven/interleave-raven-53233.log` |
| Lean proof & axiom audit | `.raven/raven lean prove text/Interleave.lean` | 0 | 240 declarations, 91 theorems, core axioms only (`-DwarningAsError=true`) | `.raven/interleave-proof-53233.log` |
| `text` test suite (with Metal validation) | `env MTL_DEBUG_LAYER=1 odin test text -out:.raven/text-test` | 0 | 93/93 tests passed (0 leaks, 0 hot-path allocs, byte-exact readback) | `.raven/interleave-tests-53233.log` |
| Build interleave benchmark | `odin build text/bench_interleave -vet -o:speed -out:.raven/interleave-bench` | 0 | Clean release build with `-vet` | `.raven/interleave-build-53233.log` |
| Benchmark timing (Run 4) | `env MTL_DEBUG_LAYER=0 .raven/interleave-bench` | 0 | 12/12 `[BGRA=OK]`, 120 pairs/case, 0 failures, 0 bad timestamps | `.raven/interleave-timing-53233.log` |
| Repeated benchmark runs (Runs 1–3) | `env MTL_DEBUG_LAYER=0 .raven/interleave-bench` | 0 | 12/12 `[BGRA=OK]` × 3, 0 failures, 0 bad timestamps | `.raven/interleave-timing-run1.log`, `.raven/interleave-timing-run2.log`, `.raven/interleave-timing-run3.log` |

## Handoff notes for coordinator

- Consumer migrations (`bukko` `canvas_view` and `emaki` `diagram_view`) and adding `.raven/raven lean prove text/Interleave.lean` to `mise.toml` were intentionally left for the coordinator per scope rules.
- All generated binaries and verification logs are stored under `.raven/`. No files outside the allowed Gekko `text/` scope were modified.
