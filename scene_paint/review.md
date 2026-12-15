# Scene Painter Review

## Verdict

**APPROVED (`approved: true`)**

All four blocking findings (B1–B4) and all four non-blocking recommendations from the prior review are resolved and verified in run `scene-paint-check.fkywviu1`. Every obligation in [design.md](design.md) and the task specification is backed by current, complete, uncorrupted command evidence (`overall_exit: 0`, 113/113 commands matching expected exit statuses, zero leaks, zero Metal validation diagnostics, and 11/11 effective negative controls after a clean unmodified baseline).

---

## Scope & Evidence Inspected

- **Design & baseline**: `scene_paint/design.md`, `scene_paint/design-review.md`, `scene_paint/implementation.md`, `scene_paint/tests.md`, `AGENTS.md`, `.agents/skills/odin-package-design/SKILL.md`.
- **Production source**: `scene_paint/{decide,paint,native,host,hooks}.odin`.
- **Proofs, model & replay**: `scene_paint/Contract.lean`, `scene_paint/ContractDriver.lean`, `scene_paint/contract_test.odin`, `scene_paint/painter.qnt`, `scene_paint/replay/main.odin`.
- **Tests, executables, probes & gate**: `scene_paint/{admission,lifecycle,adapter,alloc,batch,pixels,stability,hit,fixture,c2_support}_test.odin`, `scene_paint/consumer/`, `scene_paint/smoke/`, `scene_paint/bench/`, `scene_paint/probes/` (`expect.json`, `ok.odin`, 18 `fail_*.odin` probes), `scene_paint/check.py`.
- **Run evidence (`scene-paint-check.fkywviu1`)**:
  - `.raven/scene-paint-check.log` (127 lines, uncorrupted header through `COMPLETE run=scene-paint-check.fkywviu1 exit=0 commands=113`) and `.raven/scene-paint-check.fkywviu1/index.log`.
  - `.raven/scene-paint-check.fkywviu1/manifest.json` (`overall_exit: 0`, `complete: true`, 113 commands, 46 pinned source hashes verified unchanged).
  - `.raven/scene-paint-check.fkywviu1/bench/bench.json`, `.raven/scene-paint-check.fkywviu1/pixels/{debug,speed}/` (37 JSON records and 74 raw BGRA images per mode), and all 113 individual logs (`001`–`113`) under `.raven/scene-paint-check.fkywviu1/logs/`.

---

## Resolution of Prior Review Findings

| Item | Status | Evidence in `scene-paint-check.fkywviu1` |
| --- | --- | --- |
| **B1.** Counted benchmark scratch-allocation assertion & standalone leak tracking | **Resolved** | Dead `Event.Scratch` removed from `hooks.odin`, `alloc_test.odin`, and `bench/main.odin`. `bench/main.odin` wraps `context.allocator` in `mem.Tracking_Allocator` during `BENCH_COUNTS` builds and asserts `0` allocations/`0` frees across the warm `draw` loop, exactly `iters` allocations/`iters` frees across the warm `capture` loop, and `0` leaks/`0` bad frees at exit (`091-bench-counted-run.log`, `BENCH_DONE counted=1`). `alloc_warm_paths_tracked` verifies the same contract as a unit test in debug and speed (`050`, `066`). `smoke/main.odin` wraps the full run in `mem.Tracking_Allocator` and fails with exit `3` on leaks/bad frees (`084`, `087` exit 0). |
| **B2.** Machine identity & device memory architecture in bench and manifest | **Resolved** | `check.py` populates `BENCH_MACHINE` from `sysctl -n hw.model`, `platform.machine()`, and macOS version (`Mac16,12 arm64 macOS 26.5.2`) and rejects empty/`unknown` values. `bench/main.odin` emits Metal `device` (`Apple M4`) and `unified_memory` (`true`) on all 8 rows (`089-bench-run.log`, `bench.json`). `manifest.json` records `device_memory_architecture` and explicitly flags `unexercised_hardware_paths` (`discrete_gpu_managed_sprite_upload (paint.upload_sprite .Managed branch)`, `multi_gpu_or_external_gpu_renderer_mismatch`). |
| **B3.** Batch-boundary tests, missing native checks, disabled-hook probes | **Resolved** | `batch_test.odin` adds `batch_boundary_quads` and `batch_boundary_labels` across `127`/`128`/`129` entries (`#assert(metal.QUAD_BATCH_CAPACITY == 127)`), verifying every fill/clear neighbor, every label clip including the overflow batch, total changed pixel conservation, and draw == capture byte identity (`050`, `066`). `native_check_rows` adds nil attachment-0 texture (`.Bad_Input`), `renderTargetHeight` mismatch, `.Memoryless`, `sampleCount=4`, and `._2DArray` (`.Metal`), failing rather than skipping if not constructible (`050`, `066`). Added `fail_hooks_armed.odin`, `fail_type_mode_observed.odin`, and `fail_type_key_observed.odin` covering every disabled instrumentation symbol (`031`–`049`, 19/19 probes). |
| **B4.** Corrupted `.raven/scene-paint-check.log` when stdout redirected to it | **Resolved** | `check.py` checks `os.path.samefile(sys.stdout.fileno(), LOG_INDEX)` and routes index lines exclusively through flushed stdout when redirected, while always writing a clean copy to `<evidence>/index.log`. `.raven/scene-paint-check.log` contains an intact header (`RUN`, `DIR`, `MANIFEST`, `STARTED`, `STATUS running`), all 113 `LOG` entries starting from `001-odin-version.log`, `STATUS finished`, and `COMPLETE run=scene-paint-check.fkywviu1 exit=0 commands=113`. |
| **Non-blocking 1–4.** Shared `encode_scene`, explicit `.HazardTrackingModeTracked`, theorem regex, doc headers | **Resolved** | `paint.odin` extracts `@(private) encode_scene` used by both `execute_draw` and `capture` (`native.odin` no longer imports `text`); `native.odin:182` passes `MTL.ResourceOptions{.HazardTrackingModeTracked}`; theorem control regex matches single-line `theorem <name> ... := by` so `manifest.json` records `"broken_theorem": "pixel_in_row"` matching `109-control-theorem-mutant.log`; `implementation.md` and `tests.md` clarify historical vs current status. |

---

## Obligation Audit Summary

| Obligation | Result | Verification Evidence |
| --- | --- | --- |
| Public Odin-native API, `window.Hooks` adapter & external consumer | Pass | `scene_paint/consumer` imports only `scene_paint`, `ui`, `window`, and `core:{fmt,mem,os}` (no Metal/AppKit/Foundation/gpu/gputest), compiles the documented borrowed-frame example (`show_example`), passes 30 checks and 1 hook-free unit test with zero leaks in debug and speed (`014`–`017`, `020`–`023`). |
| Package boundaries, visibility & dependency closure | Pass | `deps.py` (`024`–`025`), compiler dependency exports, `otool -L` system-only framework checks (`015`, `021`, `052`, `068`, `083`, `086`), reverse-dependency builds (`026`–`030`), and 19/19 compile probes (`031`–`049`) verify exact production closure (`ui`, `bridge`, `text`, `metal`, `window`; no `gputest`, `gpu`, `surface`, `images`) and hidden private/hook symbols. |
| Lean proofs & executable oracle correspondence | Pass | `.raven/raven lean prove scene_paint/Contract.lean` (`005`) audits 142 declarations / 118 theorems with zero warnings and only `propext`/`Classical.choice`/`Quot.sound`. Published `Contract.olean` (`006`) drives `ContractDriver.lean` (`007`) emitting 1631 keyed rows (`layout`: 289, `capacity`: 400, `generation`: 25, `clip`: 612, `admission`: 305) matched 1:1 against production Odin procedures in debug and speed (`050`, `066`). |
| Quint model & strict ITF replay | Pass | `.raven/raven quint check` (`008`), Rust-backend `quint test` (`009`: 14 directed traces, 143 states, seed 12345), and `quint run` (`010`: 100 random traces, 6100 states, invariant `safe`, seed 12345) replay cleanly against real `init`/`draw`/`capture`/`release`/`destroy` in debug (`053`–`065`) and speed (`069`–`081`), exercising every required `(op, res)` pair and all draw (1..3) and capture (1..9) fault sites, while rejecting all 6 malformed/corrupted negative ITF fixtures. |
| Real pixel evidence, stability, hit-testing, batching & allocation sweeps | Pass | 85/85 unit tests pass in debug (`-debug -o:none`, `050`) and speed (`-o:speed`, `066`) with `-vet`, `MTL_DEBUG_LAYER=1`, memory tracking, bad memory fatal, and 1 test thread. 37 JSON records and 74 raw BGRA images per mode (33 differing pairs) with recomputed FNV-64 hashes verify 1x/2x paired labels on/off, Latin + Japanese ink, fractional clip edges, label ordering, draw == capture identity, 127/128/129 quad and label batch boundaries, 100x repeatability, resize roundtrip, `ui.window_pick` edge preservation, failing-allocator sweeps, warm-path zero-alloc draw / 1-alloc capture, and full adapter/native-check matrices. |
| Noninteractive window smoke | Pass | Debug (`084`) and speed (`087`) complete cleanly with `activate = false`, `SMOKE_FIRST_SUBMITTED pid=44956`, `SMOKE ok frames=5 submitted=4 pid_samples=7`, `NSApp.isActive == false` on every live draw, synchronized unchanged frontmostApplication PID, `Reason.Requested`, 1 `on_close`, settled GPU completion, and zero leaks/bad frees under `mem.Tracking_Allocator`. |
| Warm-reuse benchmark | Pass | Uninstrumented speed (`089`, `bench.json`) reports 8 rows across 1x/2x draw & capture for unchanged and changing-label scenes (`Apple M4`, `unified_memory: true`, `Mac16,12 arm64 macOS 26.5.2`, 1x unchanged draw median 69.42 us, 2x 90.58 us; 1x unchanged capture median 845.12 us, 2x 730.50 us; cold first times reported separately). Counted speed run (`091`) confirms 0 warm draw allocations/rebuilds/uploads/waits, `iters` warm capture pixel allocations, and 0 leaks. |
| Clean baseline & targeted negative controls | Pass | All 11 isolated single-defect controls (`092`–`113`) pass clean baseline and fail mutant with the exact intended diagnostic (`layout-guard`, `admit-stale`, `publish-on-failed-resize`, `widen-fractional-clip`, `omit-label`, `reverse-labels`, `bypass-cache-key`, `leak-owned-allocation`, `theorem` on `pixel_in_row`, `itf-expectation`, `missing-oracle-row`), with all 46 pinned source SHA-256 digests unchanged afterward. |

---

## Explicitly Noted Unexercised Paths & Proof Boundaries

As required by [design.md](design.md), the following limits remain explicitly recorded rather than implied:

1. **Hardware paths unexercised on Apple M4 unified memory**: the discrete-GPU `.Managed` sprite upload branch (`paint.upload_sprite`) and multi-GPU / external-GPU renderer mismatch checks are not exercisable on this machine and are explicitly listed in `manifest.json` (`unexercised_hardware_paths`).
2. **Smoke visibility**: the noninteractive window smoke proves real AppKit/Metal execution, non-activation, frame submission, GPU completion, and clean teardown, not on-screen visual display.
3. **Proof scope**: `Contract.lean` proves the pure mathematical layout, capacity/order, generation, dyadic clip-coverage, and ordered first-failure admission decisions; arbitrary floating-point rounding, CoreText shaping/fallback, GPU driver execution, and allocator behavior are covered by native tests rather than Lean proofs.
