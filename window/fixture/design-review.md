# Native Backing Scale Fixture — Design Review

## Verdict

**APPROVE** (`approved: true`).

`window/fixture/design.md`, `window/fixture/proofs/Fixture.lean`, and `window/fixture/scale.qnt` are consistent with `window` production sources, real callers, the pinned Odin `dev-2026-12` Darwin bindings, `verify.py`, and `.riela/workflows/window-fixture/README.md`. No blocking defects were found. Five non-blocking implementation notes are recorded below to prevent subtle bugs during implementation.

## Independent Verification Basis

Reviewed `window/fixture/design.md`, `window/fixture/proofs/Fixture.lean`, and `window/fixture/scale.qnt` against:

- **Workflow & repository contracts:** `.riela/workflows/window-fixture/README.md`, `.riela/workflows/window-fixture/verify.py`, `AGENTS.md`, `ODIN-PACKAGES.md`, `.agents/skills/odin-package-design/SKILL.md`, and `.agents/skills/odin-package-design/scripts/{deps,darwin_imports}.py`.
- **Production `window` sources & callers:** `window/{appkit,backend,frame,types,session,classes,backdrop_darwin}.odin`, `window/window_test.odin`, `window/demo/main.odin`, `window/backdrop/consumer/main.odin`, `scene_paint/smoke/main.odin`, and `gputest/fixture.odin`.
- **Pinned toolchain & Raven sources:** Odin `dev-2026-12` (`vendor:darwin/AppKit/{NSScreen,NSWindow}.odin`, `vendor:darwin/MetalKit/MTKView.odin`, `vendor:darwin/Metal/MTLDrawable.odin`, `vendor:darwin/QuartzCore/CAMetal.odin`, `core:sys/darwin/CoreGraphics/CoreGraphics.odin`), `vendor/raven/cli/quint.odin`, and `vendor/raven/quint-odin/{driver,contract}.odin`.
- **Direct model/proof checks run during review:**
  - Confirmed prove log (`.raven/window-fixture-prove.log`): `.raven/raven lean prove window/fixture/proofs/Fixture.lean` passed (`74 declarations, 23 theorems, only propext/Classical.choice/Quot.sound`, exit 0) and `.raven/raven quint check window/fixture/scale.qnt` passed (exit 0).
  - Ran `mise exec -- quint run window/fixture/scale.qnt --backend=rust --invariant=safe --max-samples=100 --max-steps=60 --seed=12345 --verbosity=1`: exit 0, `100/100` traces, no invariant violation (confirming compatibility with `.raven/raven quint test`'s `--backend rust` runner).
  - Ran `mise exec -- quint test window/fixture/scale.qnt --backend=typescript`: exit 0, all 6 directed runs passed (`roundTripTest`, `unavailableTest`, `staleTest`, `partialTest`, `conflictingRevisionTest`, `sameScaleTest`).
  - Ran `mise exec -- lean --run window/fixture/proofs/Fixture.lean`: exit 0, `42` rows emitted.

Only `window/fixture/design-review.md` was written in this review.

---

## Audit Summary

1. **Public `window` API & lifetime alignment:** All five accessors named in `design.md` (`native_window`, `native_view`, `current_metrics`, `gpu_snapshot`, `request_display`) are public in `window/appkit.odin`. The contract properly accounts for `hooks.init` running before `window_go_live` publishes initial metrics (`window/session.odin`), `ak_frame_begin`'s 1-pixel drawable tolerance (`window/backend.odin`) being tightened to exact equality, `window_publish_metrics` keeping `revision` unchanged on identical tuples (`window/session.odin`), and `frame.sequence = submitted + 1` reuse after abandoned draws (`window/session.odin`).
2. **Darwin binding feasibility:** Verified in Odin `dev-2026-12` that `MTK.View` exposes `currentDrawable`, `autoResizeDrawable`, `drawableSize`, and `bounds`; `CA.MetalDrawable` embeds `MTL.Drawable` (which embeds `NS.ObjectProtocol`) exposing `texture`, `presentedTime`, `retain`, `release`, and `respondsToSelector`; `AK.Screen` exposes `screens`, `frame`, `visibleFrame`, `backingScaleFactor`, and `deviceDescription`; and `AK.Window` exposes `setFrame_display_animate`, `frame`, `screen`, `backingScaleFactor`, `convertRectToBacking`, `isVisible`, `occlusionState`, `isMiniaturized`, and `styleMask`.
3. **Package boundary & dependency closure:** Splitting pure value-only `window/fixture/policy` from the Darwin adapter in `window/fixture` lets `window/fixture/replay` link with `vendor/raven/quint-odin` without AppKit, Metal, or `window`, while `window/fixture/consumer` satisfies `verify.py`'s `deps.py` check (`--require window/fixture --require window --forbid-tests-under window`) without direct native view calls.
4. **Proof, model, and control-gate consistency:** `Fixture.lean` proves `ready_spec`, `stale_rejected`, `restore_spec`, `original_pixels`, `bounded`, and non-vacuity witness `reachable`, with 42 unique differential rows covering both verdicts of `fresh`, `ready`, and `restored`. The three planned `controls.py` single-site mutations (pixel equality, saved frame equality, strict sequence freshness) each flip distinct rows in those 42 vectors. `scale.qnt` covers all lifecycle phases, failure/rollback causes, high-water revision/sequence fences, conflicting revisions at equal revision, and explicit effect codes, and clearly separates modeled claims from native test obligations.

---

## Implementation Notes (Non-Blocking)

1. **Intervening redraw during `Ready` vs no move during draw (`design.md` lines 36, 106–108):** If an unexpected `draw` occurs while in `Ready`, `observe_draw` must not call `setFrame` or trigger immediate move/rollback inside the draw callback. Latch the capture-invalidation state in `observe_draw` and drive the `fault` rollback (`effect = 3` or `1`) on the next `poll` or `finish` outside draw.
2. **High-water fence refresh and published-tuple ownership (`design.md` lines 141–151, 162–169):**
   - Before invoking `policy` rollback on `timeout`, `cancel`, `fault`, or partial `setup`, sample live `current_metrics(w)` and `gpu_snapshot(w)` to raise `lastRev`/published tuple and `floorSeq` monotonically (rejecting any conflicting tuple at equal revision as incoherent) and fail closed when `floorSeq == max(u32)` or `changed && baseRev == max(u64)`.
   - Populate `policy`'s `lastRev` / `lastTuple` tracking from `window`'s published `Metrics` tuple (not a disagreeing native backing factor) so an incoherent sample cannot corrupt `changed` on subsequent rollback.
3. **AppKit screen identity, negative secondary origins, and wrapper views (`design.md` lines 65–82, 132–136):**
   - Obtain screen IDs from `screen->deviceDescription()` via `"NSScreenNumber"` (do not call `Screen_CGDirectDisplayID` from the generated bindings).
   - Secondary displays to the left or below the primary display have valid negative finite `NS.Rect.origin` coordinates; restrict the positive `1..8192` / `1..16384` / `{1, 2}` checks to point extents, pixel extents, and backing scale, while still verifying finiteness, non-`-0.0`, full containment of the centered integral target rect inside `target_screen.visibleFrame` (handling non-integral `visibleFrame.origin` without `constrainFrameRect:toScreen:` drift), and non-intersection with any other screen.
   - Check `view->window() == win` (and `isDescendantOf(win->contentView())` if checking hierarchy) rather than `win->contentView() == view`, so translucent/blurred wrapper hierarchies (`window/backend.odin`) remain compatible.
4. **Nil-guarding `window` accessors, idempotent `close`, and tick helper contract (`design.md` lines 41–55, 58–61):**
   - None of `window.{native_window,native_view,current_metrics,gpu_snapshot,request_display}` nil-check `w`. Always validate `f != nil`, `w != nil`, and `NS.Thread.isMainThreadStatic()` before dereferencing `w` or mutating `f`.
   - Ensure `close(f, w)` in `Hooks.close` is safe and side-effect-free even when `begin` never opened a lease (`Invalid`/`Unsupported`) or already reached a terminal state (`Restored`/`Restore_Failed`/`Closed`), and document the public tick-timer helper's exact signature and teardown pairing in `window/fixture/implementation.md`.
5. **Darwin import hygiene & scratch logs (`AGENTS.md`, `README.md`):**
   - Tag every file importing Apple frameworks under `window/fixture/` and `window/fixture/consumer/` with `#+build darwin` (or `*_darwin.odin`), and verify `darwin_imports.py . --portable window/fixture/policy --portable window/fixture/replay`.
   - Note that `window/fixture/design-check.log` currently sits in the source tree; keep generated verification logs under `.raven/` and avoid leaving transient logs under `window/fixture/`.
