# Ordered Pixel Buffers in a Scoped Color Pass — Review

## Verdict

**APPROVED (`approved: true`)**

Independently inspected the production implementation (`pixel_buffer/scoped_pass.odin`, `pixel_buffer/pool.odin`, `pixel_buffer/decisions/decisions.odin`, `pixel_buffer/decisions/pass.odin`, `pixel_buffer/decisions/pass_capability.odin`), untouched parent/core files (`gpu/pass.odin`, `gpu/resources.odin`, `gputest/*`, `pixel_buffer/region/*`, `vendor/raven/*`, `mise.toml`), Lean proofs and differential vector harnesses (`pixel_buffer/pass/PassLifetime.lean`, `ScopedClip.lean`, `lifetime/OracleScopedClip.lean`, `lifetime/scoped_clip_vector/main.odin`, `lifetime/verify_scoped_clip.py`), Quint models and replays, private seam/lifecycle tests (`pixel_buffer/pass_test.odin`), public Metal readback consumer (`pixel_buffer/pass/readback/main.odin`, `source.odin`, `matrix.odin`), dependency/visibility gate (`pixel_buffer/pass/boundaries.py`), verification drivers (`pixel_buffer/pass/check.py`, `native_controls.py`, `region_evidence.py`, `test_stages.py`, `test_native_controls.py`), benchmark suite (`pixel_buffer/pass/benchmark/*`), and fresh verification evidence in `.raven/pixel-pass-check.log`, `.raven/pixel-pass.nkoicco8/`, `.raven/pixel-pass.nkoicco8/parent-region/`, and `.raven/pixel-buffer-20261218-122303-21688/`.

All five blocking findings from the previous review have been genuinely resolved without weakening any oracle or introducing regressions, and every requirement in `.riela/workflows/pixel-pass/README.md` is verified against fresh exit-0 evidence matching the current working tree.

---

## Resolution of Prior Blocking Findings

1. **Exit-damage callbacks and zero-observation capability probes (`pixel_buffer/pass_test.odin`):**
   - `damage_body` mode `3` now calls `track_paint` (returns `.Ok`, sets `called = true`, does not latch `first_error`) and directly returns `cast(Status)255`, exercising `pass_body_exit` raw-byte normalization (`255 -> .Input`).
   - `damage_body` mode `4` zeroes `cell^` in `damage_paint` and returns `.Ok` directly without a second child call, exercising the `pass_body_exit` cell-integrity check (`.Stale`).
   - `pass_capability_zero_case` verifies `pass_native_observations` stays unchanged across all five non-`Body` phases (`.Idle` -> `.Closed`, `.Opening`/`.Painting`/`.Drawing`/`.Closing` -> `.Busy`) and inside `capability_body` for copied cell, stale ID, `nil` renderer, and a distinct foreign non-nil renderer (`other_r`) for both `paint_in_pass` and `draw_region_in_pass`.

2. **Non-tautological `observe_draw` precedence seams and genuine source/target aliasing (`pixel_buffer/pool.odin`, `scoped_pass.odin`, `pass_test.odin`, `pass/readback/main.odin`, `pass/readback/source.odin`):**
   - Removed post-return `pass_force_observe_device` from `scoped_pass.odin`. Injected `pass_obs_device`, `pass_obs_phase`, and `pass_obs_target` directly at their respective predicate sites in `observe_draw` (`pool.odin:807-824`).
   - `pass_simultaneous_case` exercises all three simultaneous fault combinations (`{Device, Phase, Target}` -> `.Device`, `{Phase, Target}` -> `.Phase`, `{Target}` -> `.Target`) with an empty clip, proving `.Device > .Phase > .Target > skip` while preserving an earlier bound sibling and leaving the failing ticket `Ready` with zero counter advance.
   - Both `pass_test.odin` (`alias_target`, `alias_body`) and the public consumer `readback/main.odin` (mode `6`, `alias_body`) construct a real `.RenderTarget` texture backed by the `Direct` source's IOSurface, open a real scoped pass (`check_overlay == .None`, distinct texture pointer, matching `IOSurfaceGetID`), and verify both visible and empty-clip draws are rejected `.Target` with the ticket remaining `Ready`.

3. **Legacy pool `tls_in_pool` release-callback reentry and buffer-backed target rejection (`pixel_buffer/pass/readback/main.odin`, `source.odin`):**
   - Mode `5` exercises `CVPixelBufferCreateWithBytes` release-callback reentry during `pb.cancel` (where the pool holds the sole remaining retain and `tls_in_pool == true`, `tls_in_pass == false`, requiring `with_pass(...) == .Busy`) and verifies `pb.destroy` returns `.Busy` without firing the callback while a slot is live, before `cancel` fires it and `destroy` succeeds.
   - Mode `6` exercises `bad_target(p.r, 6)` constructing a buffer-backed texture (`tex->buffer() != nil`) and confirms `with_pass` rejects it `.Target`.

4. **Complete `prepare_scoped_region` vectors, malformed-slot guard, exact counts, and audited closures (`pixel_buffer/decisions/decisions.odin`, `OracleScopedClip.lean`, `scoped_clip_vector/main.odin`, `verify_scoped_clip.py`, `check.py`, `boundaries.py`):**
   - `OracleScopedClip.lean` and `scoped_clip_vector/main.odin` now emit and compare all 6 `Region_Axis` source-mapping fields (`u.axis`, `u.start`, `u.denominator`, `v.axis`, `v.start`, `v.denominator`) in addition to `(status, visible, x, y, w, h)` across all orientations and shifted/reversed starts.
   - Family F adds the full 4x5 slot-limit grid (`capacity in {0,1,16,17}` x `slot in {0,1,16,17,max(u32)}`), which uncovered and motivated the real bounds guard `u64(t.slot) >= u64(MAX_SLOTS)` in `ticket_gate` (`pixel_buffer/decisions/decisions.odin:404`).
   - `verify_scoped_clip.py` and `check.py` enforce exact `EXPECTED_CASES = 658` (`debug 658 scoped-clip vectors matched`, `speed 658 scoped-clip vectors matched`).
   - `boundaries.py` audits `lifetime/scoped_clip_vector` and `lifetime/scoped_pool_consumer` in `PACKAGES` and checks all 25 private symbols (including all 9 new seam/counter symbols) in `PRIVATE`.

5. **Temporary scratch directory cleanup (`pixel_buffer/pass/native_controls.py`, `test_native_controls.py`):**
   - `native_controls.py` wraps its scratch directory in `with tempfile.TemporaryDirectory(prefix='run.', dir=_base) as _scratch:`, backed by `test_main_removes_scratch_run_directory_on_error`.
   - Verified on disk that the fresh integrated run (`10:58`–`12:23`) leaked zero `run.*` directories under `$(python3 -B scripts/odin_paths.py)` (the only remaining older entries are empty pre-fix `run.lzw9kouq`/`run.l0et4_0e` from `07:41`/`07:43` and an older manual build directory).

---

## Verified Evidence Summary

- **Integrated verification log (`.raven/pixel-pass-check.log`):**
  - `mise run build:raven`: exit `0`
  - `pixel_buffer/pass/check.py` in fresh `.raven/pixel-pass.nkoicco8`: exit `0`
  - `mise run verify:pixel-buffer` in fresh `.raven/pixel-buffer-20261218-122303-21688`: exit `0`
- **Pass manifest & provenance (`.raven/pixel-pass.nkoicco8/`):**
  - `manifest.json`: `complete: true`, `failures: []`, `skipped: []`, exact 10 distinct nonempty relative logs (`lean`, `vectors`, `quint`, `replay`, `debug`, `speed`, `deps`, `native`, `mutations`, `benchmark`).
  - `sources.json`: `1088/1088` files across `gpu`, `gputest`, `pixel_buffer`, and `vendor/raven` match disk SHA-256 exactly.
  - Tooling (`provenance.log`): Odin `dev-2026-12-nightly:709b1cf`, Quint `0.35.0`, `.raven/raven` (`raven-cli 1`).
- **Proofs, vectors, Quint, replay, and Python unit tests:**
  - `ScopedClip.lean` (62 decls, 55 theorems) and `PassLifetime.lean` (129 decls, 55 theorems) pass `.raven/raven lean prove` and `audit_axioms.py defs` with only `propext/Classical.choice/Quot.sound`.
  - Differential vectors: `48300` `PassLifetime` vectors + `23` retained-end mutants and `658` `ScopedClip` vectors match in both debug and speed.
  - Quint & replay: all 5 models (`scope`, `pool`, `two_pool`, `scoped_pool`, `scoped_two_pool`), 36 directed tests, Rust random runs, and `quint-odin` debug/speed replays pass (including `borrowTest` stale-serial mutant control).
  - Python driver unit tests: `89` (`pixel_buffer/pass`) + `24` (`pixel_buffer/pass/lifetime`) = `113` tests, `OK`.
- **Debug, speed, deps, native readback, mutations, and benchmark:**
  - `debug.log` & `speed.log`: `pixel_buffer/decisions` (`47`), `gpu` (`1`), and `pixel_buffer` inline private (`1` test emitting all `10` `PASS_CASE` witnesses) pass with `-vet -strict-style -warnings-as-errors`, `ODIN_TEST_TRACK_MEMORY=true`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, and Metal API+GPU validation.
  - `deps.log`: all package closures, `otool -L` linkage checks, `source.odin` native-import boundary, positive `with_pass` access, and 25 negative private-symbol probes pass.
  - `native.log` & `mutations.log`: `MTLDebugDevice`/`MTLDebugCommandBuffer` on `Apple M4`, `256` mixed scenes (`119680` pixels, `512` video, `768` host, `3840` overlap, `max_error=1`), `balanced fixture commands=265 setup=256 readback=261 importer=523 hot_allocations=0`, `11` scopes / `4` discarded commands, plus pristine/mutant/restored Lean, Odin (`parent-window`, `source-origin`, `visible-retry`, `23` end-obligations), and native pixel (`overlap`, `restore`, `order`) controls.
  - `benchmark.log`: unvalidated `-o:speed` paired AB/BA 100-sample timing (`PIXEL_BUFFER_COUNTERS=false`) separated from accounting (`true`), with `report.json` and 20 mutation controls passing.
- **Unchanged parent regressions:**
  - `pixel_buffer/region/check.py` (`.raven/pixel-pass.nkoicco8/parent-region/manifest.json`): `complete: true`, `failures: []`, `skipped: []`, `123/123` `sources.json` hashes matching disk, all 10 stage logs audited, exit `0`.
  - `mise run verify:pixel-buffer` (`.raven/pixel-buffer-20261218-122303-21688/manifest.json`): all 8 stages, `114` commands, `47` decisions + `32` `pixel_buffer` tests in debug and speed under `MTLDebugDevice`/`MTLDebugCommandBuffer`, all 17 parent mutations killed, exit `0`.
