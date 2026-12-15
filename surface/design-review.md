# Surface Design Review

## Verdict

**APPROVED (`approved: true`)**

`surface/design.md` satisfies all parity, boundary, bounds, ownership, and verification requirements and resolves all five prior review findings (R1–R5). No blocking repairs remain; the design is ready for implementation.

## Audit Summary

| Area | Status | Notes |
| --- | --- | --- |
| Reference parity (`host_target`, `fx_produce`, `fx_present`, `host_make_pipeline`, `smoke_sample`, `composite.metal`) | Pass | Replaces all five frozen native paths in `.raven/surface-reference/odin/reader_window/{host.odin,smoke.odin,composite.metal}` and eliminates raw `MTL` usage at application call sites (`gpu.completed` + `gpu.encode_quads` cover `use_completed` and `fx_clear`). Preserves no-copy, no-blend 1:1 fullscreen triangle composition into framebuffer-only `MTKView` drawables without waits or CPU copies. |
| Package boundary & dependency closure | Pass | Single Darwin-only `surface` package importing only `../gpu`, `../metal`, and toolchain packages; no `window`, `AppKit`, `images`, `bridge`, `ui`, or application policy. Uses `#+test` on test files, compiles `SURFACE_TEST_HOOKS` off for production/consumer builds, and validates exact `Path("surface")` membership plus exact `{surface/consumer, surface, gpu, metal}` closure via `-export-dependencies:json` alongside `deps.py` and `otool -L`. |
| Ownership, lifetimes & invalidation (R1, R4) | Pass | `Compositor` snapshots and retains (`+1`) `device` and `queue` at `init`, balances both on rollback/`destroy`, and assigns a monotonic nonzero `id: u64` via atomic CAS without wrapping or resetting. `Target` records `(owner, owner_id)` and checks owner/id/device and live renderer snapshot equality across `ensure`, `begin`, `composite`, and `probe`. Stale targets allow only `size_of_target` and `release` (neither dereferencing `owner`). `init`, `ensure`, and `composite` scope their own `NS.scoped_autoreleasepool()` while `begin`..`commit`/`discard` stay inside the caller's pool. Odin struct-field convention vs `@(private)` helpers, untyped `Completion :: NS.Block` ABI contract, explicit `.Tracked` hazard mode, and `size_of_target(nil) == {0, 0}` are all accurately specified. |
| Irreversible producer boundary & Metal pass validation (R3) | Pass | Single `Producer` derives empty/painting/prepared directly from `(cmd, enc)` with no duplicate ledger; `end_attach` attaches before returning the borrowed `cmd` for `ticket_submit`, and `commit` is infallible with no fallible work or queries after acceptance. `composite` guards `NS.UInteger` destination extents (`<= MAX_DIM`) before any `int` conversion (including before `gpu.check_overlay`), checks `cmd->commandQueue() == c.queue`, checks aliasing (`dest == src`, `parentTexture()` chain, `rootResource() == (^MTL.Resource)(src)`) without rejecting IOSurface-backed `MTKView` drawables, and verifies attachment 0, color slots `1..<8`, depth/stencil attachments, render target area/array length, and `rasterizationRateMap` using selectors verified present in Odin dev-2026-12 `vendor:darwin/Metal`. |
| Lean proof & oracle correspondence (R5) | Pass | Keeps `surface/Geometry.lean` pure for `.raven/raven lean prove` (warnings-as-errors + axiom audit) and publishes the audited `.olean` via `.raven/raven lean olean` into a private run `RAVEN_LEAN_OLEAN`/`LEAN_PATH`. Isolates `IO` in `surface/GeometryDriver.lean`, passes oracle rows via fail-closed `SURFACE_GEOMETRY_ORACLE`, and checks exhaustive keys/extremes directly against the production Odin helpers. |
| Quint model, replay & negative controls (R2, R5) | Pass | `surface/producer.qnt` guards `ensure`/`release`/`destroy` with `producer == Empty`, guards `commit` with `Prepared`, models logical compositor generations for stale targets across `destroy` + re-`init`, and models nil-handler refusal and injected post-end attach failure. Uses `.raven/raven quint check`, `quint test --backend rust --out-itf` for required directed traces, and `.raven/raven quint simulate ... safe 100 60 12345`. `surface/replay` runs under `-define:SURFACE_TEST_HOOKS=true` with one outer autorelease pool per trace and unconditional teardown (`discard`, drain, `release`, `destroy`, pool drain) before memory-tracking checks. All seven negative controls are well-defined and executable in symlinked `.raven/<run>/mut/<case>/` workspaces (isolated pure-helper check for `x < w -> x <= w`, `<= 500 ms` monotonic callback bound for `missing producer callback`). |

## Prior Findings Resolution

* **R1 (Compositor identity & snapshotted renderer handles):** Resolved (`surface/design.md:44-45, 82, 125`).
* **R2 (Quint preconditions, replay pool/teardown safety, compile-time test-hook seam):** Resolved (`surface/design.md:108-118`).
* **R3 (Exact `NS.UInteger -> int` guard and Metal pass/alias predicates):** Resolved (`surface/design.md:72-78, 125`).
* **R4 (Odin visibility/typing accuracy, `ensure`/`composite` pooling, `.Tracked`, `size_of_target(nil)`, exact consumer closure):** Resolved (`surface/design.md:7, 24, 42, 45, 47, 51, 116, 126`).
* **R5 (Pure `Geometry.lean` vs `GeometryDriver.lean`, oracle handoff, executable negative controls):** Resolved (`surface/design.md:98-102, 124, 132-144`).

## Required Repairs

None.

## Implementation Notes (Non-Blocking)

* In `composite`, keep the `raw_w <= NS.UInteger(MAX_DIM) && raw_h <= NS.UInteger(MAX_DIM)` check strictly ahead of calling `gpu.check_overlay` (since `gpu.check_overlay` casts `target->width()`/`height()` directly to `int`).
* In `probe`, check `t == nil || t.tex == nil` before dereferencing `t.owner`, and check `c.id != 0 && c.id == t.owner_id` before consulting `c.renderer` so stale targets after `destroy` never dereference a cleared renderer pointer.
* Ensure `surface/check.py` isolates the `x < w -> x <= w` negative control to the pure geometry oracle test (via `-define:ODIN_TEST_NAMES=...`) so it always fails cleanly on the oracle mismatch rather than issuing an out-of-bounds native `getBytes` call under `MTL_DEBUG_LAYER=1`.
