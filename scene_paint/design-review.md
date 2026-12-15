# Scene Painter Design Review

## Verdict

**APPROVED (`approved: true`)**

The revised [scene_paint/design.md](scene_paint/design.md) resolves all five blocking specification gaps (R1–R5) from the prior review with full parity against the pinned repository packages, sound bounds and ownership rules, deterministic error precedence, and checkable Lean, Quint, pixel, smoke, and negative-control obligations. No further design repairs are required before implementation.

## Scope & Reference Basis

Audited the revised `scene_paint/design.md` against:
- `ui/{geometry,scene}.odin`
- `bridge/bridge.odin`
- `text/{index,line,raster,painter,composite}.odin` and `text/sprite.metal`
- `metal/{geometry,renderer}.odin` and `metal/shaders.metal`
- `window/{types,frame,session,backend,appkit}.odin` and `window/demo/main.odin`
- `surface/{surface,hooks}.odin`, `gpu/pass.odin`, `gputest/{fixture,readback}.odin`, `text/gpu_test.odin`
- `ODIN-PACKAGES.md`, `AGENTS.md`, `.agents/skills/odin-package-design/{SKILL.md,scripts/deps.py}`
- `vendor/raven/cli/lean.odin`, Odin `vendor/darwin/Metal/MTLCommand.odin`, and local `quint {test,run} --help`.

Only `scene_paint/design-review.md` was written in this review.

## Audit Summary

| Area | Status | Notes |
| --- | --- | --- |
| Public API & `window.Hooks` adapter | Pass (R1, R4 resolved) | Publishes opaque `Painter :: struct { state: rawptr }`, `Host` with `user`, `on_init`, `on_close`, and `draw`, and `hooks() -> window.Hooks`. Session ownership is tracked by exact `(Host, window)` token so `hooks().close` never destroys a rejected or mismatched painter even though `window_enter_init` sets `init_entered` before calling `hooks.init`. Eager adapter binding vs lazy direct-draw binding (both rolling back to `Unbound` on failure) is unambiguous. Minimal borrowed-frame example compiles cleanly against `ui` and `window` with no native imports or types. |
| Error classification & guard precedence | Pass (R2 resolved) | Complete deterministic admission order for `init`, `draw`, and `capture`. Covers `p == nil` vs zero state vs mode conflict (`.Not_Ready`), `scene.scene == nil` vs `!initialized || close_after || close_requested` (`.Not_Ready`), `generation == 0` (`.Bad_Input`) vs `< published` (`.Stale`), finite straight `[0, 1]` RGBA, `effective_scale > 64` (checked for nonempty label lists before binding), all 12 `text.Error` variants, and ordered draw native checks before any cold binding or sprite staging. |
| Bounds, rounding & discrete-GPU feasibility | Pass (R3 resolved) | Unambiguously caps `staging_bytes = aligned_pitch * h <= 2^28` (256 MiB) using checked `int` arithmetic and aligns the Lean spec and `4097x16380` boundary vector. Pre-conversion capture guard `[0.5, 16384.5)` before `int(math.floor(prod + 0.5))` avoids IEEE-754 half-way rounding past bounds. Draw prechecks `NS.UInteger` texture extents (`1..16384`) before narrowing, `queue->device()`, `cmd->commandQueue()`, `cmd->status() == .NotEnqueued`, `.Memoryless`, attachment 0 properties, and unused color/depth/stencil slots (all selectors verified in Odin `vendor/darwin/Metal`). Capture uses `.Private` + `{.RenderTarget}` + `.Tracked` target and grow-only `.Shared` `.Tracked` readback buffer; discrete sprite upload uses `.Managed` + `replaceRegion` with explicit empty-bitmap (`texture = nil, ready = true`) handling; cache keys canonicalize `-0.0` to `+0.0` and deduplicate across active and staged slots within `2 * max_labels` stable records. |
| Ownership, privacy & package closure | Pass (R1, R4 resolved) | Draw mode snapshots and retains (`+1`) `renderer.device` and `renderer.queue` before pipeline creation and releases both after pipeline destruction on rollback/teardown. `metal.renderer_init` diagnostic ownership and independent readiness checks prevent leaks under failing allocators. `@(private) SCENE_PAINT_TEST_HOOKS :: #config(SCENE_PAINT_TEST_HOOKS, false)` gates all instrumentation symbols; `#+test` is required on `scene_paint/*_test.odin` so `deps.py` audits the exact production closure; compile-fail probes cover private helpers, backing types, the private flag, and disabled hooks. |
| Lean, Quint replay, smoke & check gate | Pass (R2, R3, R5 resolved) | Standalone Lean theorems (`Contract.lean` via `.raven/raven lean prove` + isolated `RAVEN_LEAN_OLEAN` driver) cover capture layout, capacity/prefix ordering, generation monotonicity (including `max(u64)`), dyadic power-of-2 clip coverage, and first-failure admission selection. Quint model explicitly tracks the 17-field tuple including draw `pending`, `submit`, `abandon`, `in_flight`, `submitted`, `abandoned`, `retired`, `drain`-before-`destroy`, and cold-failure rollback to `Unbound`, with pinned `--backend rust --seed 12345 --max-samples 1` directed runs and 100-trace random runs verified against local `quint` CLI options. Smoke test verifies live `frontmostApplication` PID synchronized after first submitted frame plus in-process `NSApp.isActive == false` on every live draw, closing on a later callback so `submitted = finished = completed >= 3`. Check harness specifies `scripts/odin_paths.py` temp isolation, `.raven/scene-paint-check.log` startup/finalization indexing `.raven/scene-paint-check.XXXXXXXX/`, debug+speed `-vet` + bad-memory-fatal runs, and single-edit negative controls after clean baseline. |

## Required Repairs

None. All prior required repairs (R1–R5) are satisfied.

## Non-Blocking Implementation Reminders

1. Guard nil intermediate Objective-C pointers (`colors`, `att`, `colors->object(i)`, `depth`, `stencil`) explicitly during draw native prevalidation before dereferencing or reading properties.
2. Ensure `metal.renderer_init` on capture binding receives the painter's allocator so any diagnostic string allocation is tested and freed under the failing-allocator sweep.
3. Keep `scene_paint/consumer` and `scene_paint/smoke` separate executables so the native-free consumer never imports AppKit while the smoke observer asserts `NSApp.isActive == false`.
