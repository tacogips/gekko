# Measuring Copy Acquisition Stalls — Implementation Notes

## Scope and Boundary Compliance

Implemented the approved Copy acquisition stall probes, opt-in speed driver, fail-closed stream/report auditor, and verification runner strictly within the allowed directories while leaving `design.md`, `Timing.lean`, `design-review.md`, shipping policy, resource lifetimes, workflows, and existing baseline benchmark/report/gate schemas untouched:

- `pixel_buffer/api.odin`: Added a compile-time gated (`PIXEL_BUFFER_STALL_PROBE`, default `false`) probe interface wrapped at file scope in `when STALL_PROBE`. Zero new imports were added, `OPT_BENCH`/`opt_bench_*` remain `@(private)` and unchanged, and in default or `probe-off` builds the probe types, state, and procedures do not exist at all.
- `pixel_buffer/pool.odin`: Added `when STALL_PROBE`-guarded span captures inside `import_copy` and branch/byte tracking inside `copy_rows`, with zero new imports and all existing mutation anchors (`copy_rows(...)`, `mem.copy(dst_b[y * dst_pitch:], ...)`, `retire_slot`, `destroy`, `encode_draw`) preserved verbatim.
- `pixel_buffer/pass/benchmark/source.odin`: Added `objc_class_name` (via `core:sys/darwin/ObjectiveC`) and `source_has_iosurface` inside the sole fixture file permitted to import Darwin/ObjC APIs by `pixel_buffer/pass/boundaries.py`.
- `pixel_buffer/pass/benchmark/main.odin`: Added a compile-time `when STALL_DRIVER` dispatch in `main` to `stalls_main()`, leaving the baseline benchmark path, CLI defaults, accounting, and output stream unchanged when `PIXEL_BUFFER_STALL_DRIVER` is `false`.
- `pixel_buffer/pass/benchmark/stalls.odin`: Added the opt-in speed driver (`PIXEL_BUFFER_STALL_DRIVER`, default `false`, independent of `PIXEL_BUFFER_STALL_PROBE`, default `false`), reusing `main.odin`'s `frame()`, `Scene`, `stamp()`, and `source.odin` producers.
- `pixel_buffer/pass/stalls/audit.py`: Implemented the fail-closed `copy-stalls/v1` parser, endpoint-order and wide-integer residual verifier, device-capability staging plan cross-checker, `Timing.lean`-matching nearest-rank whole-frame selector, paired delta and independent build comparison reporter, and saved-report re-verifier.
- `pixel_buffer/pass/stalls/check.py`: Implemented the foreground fail-closed runner that validates the fresh evidence directory under `.raven/raven home`, uses `scripts/odin_paths.py` scratch storage, verifies external visibility and `nm`/`otool -L` compile-out controls, builds and runs real `probe-off` and `probe-on` binaries with Metal validation variables stripped, audits clean output, runs 43 isolated negative controls and 4 positive edge-case controls, verifies byte-for-byte restoration and re-audits saved evidence from disk, and prints `COPY_STALLS_OK` alone on its line only on complete success.

## Probe Design and Design-Review Note Resolution

All four non-blocking implementation notes from `pixel_buffer/pass/stalls/design-review.md` were applied:

1. **Preserved `pool.odin` mutation anchors verbatim**:
   - `copy_rows(buf->contents(), base, w, h, pitch, plan.dst_pitch, plan.contiguous)` remains a unique standalone void statement in `import_copy`.
   - `mem.copy(dst_b[y * dst_pitch:], src_b[y * src_pitch:], int(row))` remains verbatim and unique inside `copy_rows`.
   - Actual linear branch (`linear_bulk` vs `linear_rows`) and copied logical bytes are recorded inside `copy_rows` under `when STALL_PROBE`, and tiled bytes are derived from `4 * region.size.width * region.size.height` with absent destination stride (`-`).
2. **Satisfied `pixel_buffer/pass/boundaries.py` import and build rules**:
   - All ObjC class-name inspection (`objc_class_name`) resides in `pixel_buffer/pass/benchmark/source.odin`.
   - `stalls.odin` has no `foreign`, `metal`, `darwin`, or `objc` imports and queries `hasUnifiedMemory()`, `minimumLinearTextureAlignmentForPixelFormat(.BGRA8Unorm)`, and `maxBufferLength()` through `gpu.borrow_device(s.r)`.
   - `boundaries.py` passes with exact repository directory closures, `otool -L` allowlists, and private visibility checks in both default debug (`PIXEL_BUFFER_COUNTERS=true`) and speed (`PIXEL_BUFFER_COUNTERS=false`) builds.
3. **Clean compile-out and single atomic publish**:
   - `Stall_Probe_Record` and `stall_probe_{bind_clock,unbind,arm,consume,disarm}` are wrapped in `when STALL_PROBE` at file scope in `pixel_buffer/api.odin`.
   - External `odin check` confirms `'stall_probe_arm' is not declared by 'pb'` when `PIXEL_BUFFER_STALL_PROBE` is omitted/false, and succeeds when `-define:PIXEL_BUFFER_STALL_PROBE=true`.
   - `nm` confirms positive presence (`stall_probe_count=1`) in `stalls-probe-on`, and zero references (`stall_probe_count=0`) in `stalls-probe-off` and `baseline-speed` (with `stalls_main_count=0` in `baseline-speed`).
   - Inside `import_copy`, the four inner span endpoints (`resource`, `lock`, `upload`, `unlock`) are captured in stack locals and published once into `stall_probe.record` immediately before the final `.None` return, preventing partial writes on rollback/error paths. Reaching `import_copy_unpooled` while armed sets `unpooled = true`, which the driver rejects.
4. **Foreground stdout hygiene and round-trip GPU precision**:
   - `check.py` writes all build/tool/control logs to files under the evidence directory and emits only `COPY_STALLS_OK` on stdout on success, avoiding any diagnostic regex collision with `.riela/workflows/copy-stalls/verify.py`.
   - Valid `gt.gpu_interval` `f64` timestamps are formatted with shortest exact round-trip precision via `strconv.write_float(..., 'g', -1, 64)` (with leading `+` trimmed), while invalid intervals emit explicit `false\t0\t0` and remain `null`/absent in reports.

## Stream Format, Audit Rules, and Controls

- **Stream schema (`copy-stalls/v1`)**: Tab-separated fixed-field records (`header`, per-scene `validation`, 220 ordered `row` lines covering warmup pairs `-10..-1` and measured pairs `0..99` in alternating `separate`/`shared` order with monotonically increasing `frame_id`, `scene_summary`, and EOF-terminated `done` trailer).
- **Compile-time and runtime timing hygiene**:
  - `#assert(!pb.COUNTERS)` and `#assert(!STALL_OPT_BENCH)` enforce counters and legacy `OPT_BENCH` disabled in the opt-in driver.
  - `check.py` clears `MTL_DEBUG_LAYER`, `MTL_SHADER_VALIDATION`, `METAL_DEVICE_WRAPPER_TYPE`, `MTL_HUD_ENABLED`, and `METAL_ERROR_MODE` before executing timed binaries; `stalls_main()` rejects any inherited override and verifies neither `device_class` nor `command_class` contains `MTLDebug`.
  - Pre-warmup validation renders both `separate` and `shared` with full 8,294,400-byte BGRA readback equality and SHA-256 verification (checked both within and across builds), freeing readbacks before timing.
  - Row storage (`[220]Stall_Row`) is preallocated before timing; formatting, hashing, file I/O, and teardown checks run outside timed frames.
- **Audit and statistical discipline**:
  - Endpoints are checked for all nine `Timing.lean:Copy.Ordered` inequalities before subtraction; durations and all five gaps are recomputed in Python arbitrary-precision integers and checked against emitted `residual_ns`.
  - Nearest-rank selection `(n * p + 99) // 100 - 1` sorts complete records independently by `(total_ns, frame_id)` and `(acquisition_ns, frame_id)`, keeping whole-frame stage records and paired counterparts intact, selecting the last `frame_id` for tied maxima, never summing percentiles, and never subtracting GPU time from CPU durations.
  - Sandwich controls execute 43 isolated negative fixtures (schema, run/build nonces, validation env/MTLDebug class, counters/opt_bench config, schedule reordering/parity/duplicates/truncation/trailing data/unknown tag/overflow, stale probe tokens, wrong presence on Direct/probe-off/probe-on, pitch/path/bytes mismatches, unexpected post-validation allocation, fresh-flag mismatch, outer nonmonotonicity/overlap, reversed/overlapping/escaped spans with plausible sums, residual errors, invalid/overlapping/missing-order GPU intervals, failed within-build and cross-build rendered equality, and forged-rank/swapped-stage/omitted-max report tampering) plus 4 positive edge cases (tied max selecting last ID, zero-tick inner spans, unavailable GPU on the slowest CPU frame, and tiled non-unified device plan), followed by byte-for-byte SHA-256 verification and full re-audit of the original streams and report from disk.

## Verification Evidence

All commands were executed in the foreground from the repository root with Odin `dev-2026-12-nightly:709b1cf` on Apple M4 (`Mac16,12`, macOS `26.5.2`, `unified=true`, `linear_align=16`):

- **`pixel_buffer/pass/stalls/check.py` (with inherited `MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1`)**:
  - Fresh evidence directory under `.raven`: `copy-stalls-final.1Dr0em0a`
  - Exit status: `0`, stdout: `COPY_STALLS_OK`
  - Path hygiene check on `manifest.json`, `summary.md`, `report.json`: zero local absolute paths.
  - Cross-build 1920×1080 BGRA readback equality (8,294,400 bytes) matched on both `Direct-1` and `Copy-1` (`sha256=6244a28f89bdc252ad5cd3537dc8341c68a6c5ea3087e1c56e74cc8d52d88471`).
  - Copy-1 staging reuse verified: validation `separate` allocated fresh (`alloc_empty`), validation `shared` and all 220 warmup+measured Copy-1 frames reused (`hit`, `allocated_fresh=false`, `linear_rows`, `src_pitch=7700`, `dst_pitch=7680`, `payload_bytes=8294400`).
  - Controls passed: 43 negative rejections + 4 positive edge cases + byte-for-byte restoration and re-audit.
  - Observed M4 measurements under host load (`loadavg` ~49.7–68.7 across two audited runs): slow `Copy-1` frames occurred in both `separate` and `shared` modes and in both `probe-off` and `probe-on` builds. On frames where acquisition itself stalled (e.g., 80.302 ms and 25.140 ms in run `copy-stalls-impl.OAFDg0Bh`), staging resource lookup was 0.000 ms (reuse hit), CV lock/unlock were ~0.001–0.005 ms, residual was ~0.013–0.023 ms, and >99.9% of acquisition time was spent inside the `Upload` span (`copy_rows` `linear_rows`); on other slow frames (e.g., 125.461 ms separate / 82.812 ms shared in run `copy-stalls-final.1Dr0em0a`), acquisition stayed under 0.8 ms while CPU completion `Wait` reached 124.823 ms / 81.860 ms despite sub-millisecond GPU intervals (0.245 ms / 0.410 ms). No speedup claim or machine speed threshold is made.
- **Existing baseline and gate checks (all exited `0`)**:
  - `mise exec -- sh pixel_buffer/pass/benchmark/run.sh`: exited `0` (`benchmark streams audited and mutation controls passed`, evidence `pass-benchmark.YBzKBloS`).
  - `mise exec -- python3 -B pixel_buffer/pass/boundaries.py`: exited `0` (`Scoped pass closures, linked libraries and private names verified`).
  - `mise exec -- .raven/raven lean prove pixel_buffer/pass/stalls/Timing.lean`: exited `0` (`axiom audit ok: pixel_buffer/pass/stalls/Timing.lean (77 declarations, 35 theorems, only propext/Classical.choice/Quot.sound)`).
  - `mise exec -- .raven/raven quint check pixel_buffer/optimization/staging.qnt`: exited `0`.
  - `pixel_buffer/optimization/check_native.py:static_audit()`: exited `0` (`STATIC_AUDIT_OK`).
  - `MTL_DEBUG_LAYER=1 mise exec -- odin test pixel_buffer -collection:gekko=. -vet -strict-style -warnings-as-errors -debug -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FANCY=false -define:ODIN_TEST_TRACK_MEMORY=true`: exited `0` (`Finished 32 tests ... All tests were successful`, `MTLDebugDevice`/`MTLDebugCommandBuffer` verified, zero memory leaks).
