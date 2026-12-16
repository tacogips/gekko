# CoreVideo Pixel Buffer Import — Implementation & Verification Review (Round 2)

## Verdict

**APPROVED (`approved: true`).**

All seven Round 1 blocking defects (**B1–B7**) are resolved, verified directly against the current workspace files and the fresh, clean coordinator verification run (`.raven/pixel-buffer-check.log`, artifact bundle `.raven/pixel-buffer-20261216-082140-66287/`, `exit 0`). Every SHA-256 hash recorded in `manifest.json` matches the on-disk files under `pixel_buffer/` (24/24 files, 0 mismatches, 0 unlisted files prior to writing this review), zero files outside `pixel_buffer/` were modified (`git diff HEAD` empty), all 8 stages completed in foreground execution with no skipped, timed-out, or unexecuted checks, and all 16 mutation controls plus 15 negative visibility probes killed their targets with exact predicted diagnostics.

The coordinator should run `mise run test` after integration per the workflow contract.

---

## Verified Baseline, Scope & Artifact Audit

- **Scope isolation:** `git diff HEAD --stat` and `git status -s -- gpu gputest images metal .riela` confirm zero modifications outside `pixel_buffer/`. All binaries, traces, logs, and disposable mutant checkout views live under `.raven/pixel-buffer-20261216-082140-66287/`.
- **Coordinator log integrity (B1):** `.raven/pixel-buffer-check.log` is 24,350 bytes of clean text with `0` NUL bytes, starting with `$ mise run build:raven` (`exit 0`) and ending cleanly with `pixel_buffer check: PASS`, `manifest: .../manifest.json exit=0`, and `exit 0`. `check.py` writes its own log to `<artifacts>/check.log` and prints cleanly to `stdout`.
- **Artifact freshness:** `manifest.json` records `stages_done = ["static", "odin-test", "deps", "lean", "quint", "consumer", "bench", "mutation"]` and matches all 24 `pixel_buffer/` file SHA-256 digests (`0` mismatches).
- **Toolchain & host (`manifest.json`):** Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0`, Quint `0.35.0`, macOS `26.5.2`, Xcode macOS SDK `26.5`, `Mac16,12` (Apple M4 unified memory, `arm64`).

---

## Resolution Verification (Round 1 B1–B7)

### B1. Coordinator log preservation — Resolved
- `pixel_buffer/check.py:125-128, 142-145` writes only to `self.art / "check.log"` and `stdout`. `.raven/pixel-buffer-check.log` contains both `mise run build:raven` and `check.py` output intact with `0` NUL bytes.

### B2. Production init classification, partial out-value cleanup, source ownership, and atomic counters — Resolved
- **Partial cache out-value release (`pool.odin:157-167`):** `CVMetalTextureCacheCreate` returning `rc != 0` with `cache != nil` now bumps `cache_made`, calls `CFRelease(cache)`, and bumps `cache_released`. Covered by `faults.cache` in `test_init_destroy_and_fault_prefixes`.
- **Init error classification (`pool.odin:147-174`, `draw.odin:33-38`, `decisions.odin:244-265`, `Decisions.lean:264-270`, `lifecycle.qnt:68-71`):** `make_texture_attributes() == nil` and `CV_RETURN_ALLOCATION_FAILED` (`-6662`, verified against macOS SDK `CVReturn.h:67`) return code `6` (prefix `2` -> `Allocation`), and `MTL.RenderPipelineDescriptor.alloc()->init() == nil` returns code `7` (prefix `3` -> `Allocation`). Codes `1–5` remain consistent across Odin, Lean, Quint, and replay (`failAt` 0..7).
- **Counted pipeline rollback (`draw.odin:59-69`):** `totals.pipelines_made` and `totals.pipelines_released` are now updated inside `make_pipelines` on pipeline B failure.
- **Source texture ownership (`pool.odin:522-524`):** `draw_preflight` enforces `!gpu.owns_texture(r, lease.texture)`.
- **Thread-safe counters (`api.odin:124-152`):** `bump`, `counters`, and `reset_counters` use relaxed atomic intrinsics (`atomic_add_explicit`, `atomic_load_explicit`, `atomic_store_explicit`), safe across independent per-device pools on distinct threads.
- **SDK constant naming (`cv.odin:31`):** Renamed to `CF_NUMBER_NSINTEGER :: int(15)`.

### B3. Native acceptance, aliasing, and fault-injection tests — Resolved
- `test-pixel_buffer-debug` and `test-pixel_buffer-speed` each finished **17/17 tests** with `-vet -strict-style -warnings-as-errors`, `-define:ODIN_TEST_TRACK_MEMORY=true`, zero leaks, and zero bad frees:
  - `test_direct_lease_identity`: verifies `lease.texture == CVMetalTextureGetTexture(lease.wrapper)`, `IOSurfaceGetID(src_surf) == IOSurfaceGetID(tex_surf) != 0`, `iosurfacePlane() == 0`, `tex->device() == gpu.borrow_device(r)`, and zero locks/uploads.
  - `test_owner_ids_and_wrong_pool`: verifies two live pools on the same device have distinct owner IDs, cross-pool tickets return `Owner`, and same-address reinit assigns a distinct owner ID that rejects old tickets with `Owner`.
  - `test_wrong_thread_rejected`: spawns a real thread exercising all 6 public calls (`acquire`, `poll`, `cancel`, `draw`, `init`, `destroy`) and confirms every call returns `Owner` without disturbing the live lease.
  - `test_nested_busy_inside_cv_release_callback`: invokes `poll` and `destroy` twice from inside a real `CVPixelBufferCreateWithBytes` release callback during `cancel`; both return `Busy` and retirement completes cleanly.
  - `test_non_bgra_formats_rejected`: requires at least 2 real non-BGRA formats to be created and rejected as `Format` with `input_retained == 0`.
  - `test_init_allocator_failure_and_ledger`: tests a real failing `mem.Allocator` (`Allocation`, epoch burned, pool zeroed) and a `mem.Tracking_Allocator` (1 allocation live, 0 after destroy, 0 bad frees).
  - `test_target_aliasing_rules`: exercises real render-capable CV textures on shared/distinct IOSurfaces, texture view (`parentTexture != nil`), buffer-backed texture (`buffer != nil`), self-alias, zero saved ID on distinct surface, device mixup, and nil target.
  - `test_draw_rejections_preserve_target_and_slot`: verifies Ready-slot `Alpha(5)` (`Input`), self-alias (`Target`), submitted command (`Phase`), and reads back target pixels to verify the clear color is preserved unchanged.
  - `test_encoder_device_mismatch_ends_once`: verifies foreign encoder returns `Device`, balances `encoder_begins == encoder_ends == 1`, retains no command, and keeps slot `Ready`.
  - `test_init_destroy_and_fault_prefixes` and `test_acquire_faults_roll_back`: cover `cache_attrs`, `cache_alloc`, `cache`, `descriptor`, `pipeline_a`, `pipeline_b`, `wrapper`, `nil_get`, `tex_device`, `tex_surface`, `texture`, `lock`, `base`, and `unlock`.
- `consumer-debug` and `consumer-speed` each finished **49/49 cases** with `leaks=0`, covering Direct & Copy separately for alpha `0/128/255` (`Straight` & `Premultiplied`), transparent background preservation, non-square bilinear scaling (tolerance `<= 2`), 4-in-flight reverse retirement, unsubmitted discard/cancel, Ready-slot `Alpha(5)`, non-planar non-BGRA, 60-frame 1024x1024 cache pressure with held lease pixel verification, all 4 memory stages (`before`, `during`, `after_drain`, `after_destroy`), and exact per-kind counter balance (`input=88/88 wrapper=79/79 upload=9/9 command=85/85 cache=1/1 device=1/1 pipelines=2/2 state=1/1 locks=9/9 encoders=85/85`).

### B4. Metal validation runtime evidence & diagnostic rejection — Resolved
- `check.py:107-109, 174-186` enforces `MTL_DEBUG_LAYER=1`, parses `VALIDATION device_class=... command_class=...` lines printed via `object_getClass`/`class_getName`, requires an `MTLDebug*` device class, and fails on any Metal validation diagnostics.
- Verified in all 6 validated runs:
  - `test-pixel_buffer-{debug,speed}`: `MTLDebugDevice` / `MTLDebugCommandBuffer`
  - `probe-{debug,speed}`: `MTLDebugDevice` / `none`
  - `consumer-{debug,speed}`: `MTLDebugDevice` / `MTLDebugCommandBuffer`
  - Zero validation diagnostics across all logs.

### B5. Exact dependency closures, strict `otool -L` allowlist, dual-mode builds, and visibility probes — Resolved
- `deps.py` ran with `--forbid-tests-under .` and verified exact repository directory equality on all 6 entries:
  - `decisions`: `["pixel_buffer/decisions"]`
  - `pixel_buffer`: `["gpu", "metal", "pixel_buffer", "pixel_buffer/decisions"]`
  - `probe`: `["gpu", "metal", "pixel_buffer", "pixel_buffer/decisions", "pixel_buffer/probe"]`
  - `consumer`: `["gpu", "gputest", "gputest/lifecycle", "metal", "pixel_buffer", "pixel_buffer/consumer", "pixel_buffer/decisions"]`
  - `vectors`: `["pixel_buffer/decisions", "pixel_buffer/vectors"]`
  - `replay`: `["pixel_buffer/decisions", "pixel_buffer/replay", "vendor/raven/quint-odin"]`
- `otool -L` (`check.py:99-102, 270-285`) matches frameworks by exact name (`Metal`, `Foundation`, `CoreGraphics`, `CoreFoundation`, `CoreVideo`, `IOSurface`) plus `/usr/lib/libSystem.B.dylib` and `/usr/lib/libobjc.A.dylib`, and requires strictly `["/usr/lib/libSystem.B.dylib"]` for `vectors` and `replay`. All 4 external executables were built and verified in both `debug` and `speed`.
- Visibility: `visibility-positive` exited `0`; all 15 `negative-visibility-*` probes (4 C symbols + 11 private Odin declarations) exited `1` with `'...' is not exported by 'pb'`.

### B6. Lean proofs, differential vectors, and Quint directed/randomized replay — Resolved
- **Lean prove (`lean-prove.log`):** `axiom audit ok: pixel_buffer/Decisions.lean (429 declarations, 195 theorems, only propext/Classical.choice/Quot.sound)`, exit `0`.
- **Differential vectors:** `12,748` unique rows (`0` duplicates; `2,515` layout, `10,233` transition), exercising all 23 status codes (`0..22`), all 7 layout classes, `dfail=5`, `cmd=3/4`, `u64` max axes, `pitch=65537/L/L+1`, `failAt=6/7`, and saturated generations/epochs. Exact byte-for-byte match across `lean --run`, `bin-vectors-debug`, `bin-vectors-speed`, and Python big-integer `layout_oracle`.
- **Quint directed replay:** `quint check` exit `0`; all 8 named directed tests passed on the Rust backend (8 traces, 69 steps, 1 reordered completion, 0 empty traces, all 12 `EDGE_NAMES` nonzero); `bin-replay-debug` and `bin-replay-speed` produced identical output with `leaks=0 bad_frees=0`.
- **Quint randomized replay:** 100 traces (`5,000` steps, `46` reordered completions, `0` empty traces) replayed identically in `debug` and `speed` with `leaks=0 bad_frees=0` and all 12 required edge counters strongly nonzero (`submit=322`, `reuse=657`, `import_fail=76`, `full=463`, `pending=261`, `completed=249`, `gpu_error=53`, `abandoned=124`, `ready_cancel=310`, `stale=379`, `owner=184`, `duplicate=301`).

### B7. Mutation controls across all layers and per-path benchmark accounting — Resolved
- **16 mutation controls** all passed an equivalent clean control first on the identical disposable checkout/flags, recorded baseline input SHA-256 digests, built cleanly as mutants, and failed with exact predicted diagnostics:
  - 11 `decisions/decisions.odin` controls (`layout-span`, `layout-pitch-floor`, `layout-overflow-guard`, `generation-saturation`, `stale-ticket-gate`, `bound-cancel`, `command-release`, `epoch-burn`, `direct-flush`, `destroy-busy`, `owner-first`), each verified in `mutation-*-mutant.log` to fail on the exact predicted assertion.
  - `vector-layout-span`: clean vectors matched Lean; mutant first diverged at Python-oracle-predicted row `276` (`key=[1111970369, 0, 0, 1, 1, 0, 4, 3, 0, 0]`, `lean=(7, 0, 0, 0, 0)`, `mutant=(9, 0, 0, 0, 0)`).
  - `quint-falsified-slot`: `step 3 action acquire kind STATE_MISMATCH`, sole diff `field tk.s: expected 0 actual 1`.
  - `quint-extra-field`: `step 1 action init kind DECODE` naming `fx/bogus`.
  - `shader-rb-swap`: `CASE direct_pixels_exact FAIL bad=70` matching independent `pattern_bad(7, 5, 1) == 70`.
  - `pool-dropped-release`: `CASE copy_backing_released_once FAIL released=0`.
- **Benchmark (`bench-speed` & `bench-counts`):**
  - `bench-speed` (`-o:speed`, `counters=false`, `ODIN_TEST_TRACK_MEMORY=false`, validation off): 120 measured frames (+ 12 warmup) per path at `1024x1024` and `1920x1080`, 120 valid GPU intervals each, no speedup asserted.
  - `bench-counts` (`-o:speed`, `counters=true`, tracking allocator on): `ALLOC allocations=0 frees=0 bytes_allocated=0 bytes_freed=0 peak=0 outstanding=0` at both sizes; Direct `locks=0 unlocks=0 upload_calls=0 upload_bytes=0 uploads=0 mapping_attempts=120 wrappers=120 flushes=120`; Copy `locks=120 unlocks=120 upload_calls=120 uploads=120 upload_bytes=503316480` (`1024x1024`) and `995328000` (`1920x1080`), `mapping_attempts=0 wrappers=0 flushes=0`. Complete `HARDWARE` metadata recorded (`Mac16,12`, `macOS 26.5.2`, `SDK 26.5`, `Apple M4`, unified memory, flags, validation state, depth=1, pitch, span).

---

## Non-Blocking Observations

1. **`Decisions.lean` proof scope:** Proves layout soundness, row containment, path exclusivity, guard precedence, ticket gates, init freshness/exhaustion, destroy preservation, and trace-level `Bal` ledger balance (`429` declarations, `195` theorems, standard axioms only). Standalone Lean theorems for `wf` preservation and unrelated-slot preservation remain omitted (covered by Quint `safe`, `12,748` differential vectors, and the 30,000-step Odin property walk).
2. **Minor accounting/order nits:**
   - `pool.odin:431-446` (`observe_command`) reads `n.leases[t.slot].command->status()` before `ticket_gate` (memory-safe because non-nil slot commands are retained, though gating first avoids unnecessary ObjC messaging on foreign/stale tickets).
   - `pool.odin:264` releases a non-nil `wrapper` out-value on error without incrementing `wrapper_made`/`wrapper_released` (net balance 0 either way).
   - `draw.odin:20-21` maps `NS.String` allocation failure to `4` (`Encoding`) instead of `7` (`Allocation`).
3. **Non-BGRA fixture fallback (`source_test.odin:108-117`, `consumer/source.odin:132-142`):** Because macOS refuses IOSurface-backed `32RGBA`, non-BGRA format tests fall back to `32ARGB`/plain buffers; this still proves the format gate executes ahead of surface selection and is accurately documented in `pixel_buffer/tests.md`.
4. **Historical handoff notes:** `pixel_buffer/implementation.md` and `pixel_buffer/tests.md` retain earlier worker-turn notes predating the coordinator's passing run `.raven/pixel-buffer-20261216-082140-66287/`; the authoritative coordinator evidence is `.raven/pixel-buffer-check.log` and `manifest.json`.
