# Projected Pass — Design Review (Round 2)

## Verdict

**APPROVED** (`approved: true`).

All six blocking findings and the non-blocking notes from Round 1 have been resolved in `projected/design.md`, `projected/proofs/Projected.lean`, and `projected/lifetime.qnt`. Independent verification against Gekko's `gpu`, `metal`, `gputest`, `atlas`, and `scene_paint` packages, Odin `dev-2026-12` `vendor:darwin/Metal`, `vendor/raven/quint-odin`, `vendor/raven/cli/{lean,quint}.odin`, `.agents/skills/odin-package-design/scripts/{deps,darwin_imports}.py`, and `.riela/workflows/projected-pass/{README.md,verify.py}` finds no remaining blocking defects or contract ambiguities. Ready for implementation under `projected/`.

## Independent Verification Basis

Audited `projected/design.md`, `projected/proofs/Projected.lean`, and `projected/lifetime.qnt` against:

- **Gekko sources & package rules:** `AGENTS.md`, `ODIN-PACKAGES.md`, `gpu/pass.odin`, `gpu/resources.odin`, `metal/renderer.odin`, `metal/geometry.odin`, `gputest/{types,fixture,command}.odin`, `atlas/atlas.odin`, `scene_paint/paint.odin`.
- **Workflow, skills & Raven sources:** `.riela/workflows/projected-pass/{README.md,verify.py}`, `.agents/skills/odin-package-design/{SKILL.md,scripts/deps.py,scripts/darwin_imports.py}`, `vendor/raven/cli/{lean,quint}.odin`, `vendor/raven/quint-odin/driver.odin`.
- **Pinned compiler & bindings:** Verified `odin version` (`dev-2026-12-nightly:709b1cf`) and confirmed every referenced Metal selector, property, and enum (`MTLTexture`, `MTLResource`, `MTLCommandBuffer`, `MTLRenderCommandEncoder`, `MTLDepthStencilDescriptor`, `MTLDevice.maxBufferLength`, `HazardTrackingMode`, `StorageMode`, `CommandBufferStatus`, `DepthClipMode`, `PixelFormat.Depth32Float`, `drawPrimitives:...baseInstance:`) exists in `vendor:darwin/Metal`.
- **Foreground proof and model checks:**
  - Confirmed `.raven/projected-pass-prove.log`: `.raven/raven lean prove projected/proofs/Projected.lean` passed (`60 declarations, 46 theorems, only propext/Classical.choice/Quot.sound`, exit 0) and `.raven/raven quint check projected/lifetime.qnt` passed (exit 0).
  - Re-ran `.raven/raven lean prove projected/proofs/Projected.lean` and `.raven/raven quint check projected/lifetime.qnt` directly in the foreground (both exit 0).
  - Evaluated `Projected.vectors` via `mise exec -- lean` on a disposable scratch copy outside the checkout: returned `[0, 384, 8388608, 0, 0, 0, 8192, 0, 3, 8, 0, 3, 3, 0, 4, 1]` matching `vector_values` (exit 0).
  - Ran `mise exec -- quint test projected/lifetime.qnt`: all 4 directed tests (`reverseTest`, `cancelPendingTest`, `discardTest`, `exhaustionTest`) passed (4 passing, exit 0).
  - Ran `mise exec -- quint run projected/lifetime.qnt --backend rust --invariant safe --max-samples 100 --max-steps 60 --seed 12345 --verbosity 1`: 100/100 traces passed with no invariant violation (exit 0).

---

## Resolution of Round 1 Blocking Findings

1. **Metal texture-aliasing predicate and validation order — Resolved (`projected/design.md:48-53`).**
   - Stage 4 now scans all plane sources `S` against target `T` *before* rejecting views or backing classes on either side (Stages 5–6), even when scissors are empty.
   - The aliasing predicate explicitly extends `atlas/atlas.odin:501-514` to check `S == T`, `S->parentTexture() == T`, `T->parentTexture() == S`, `R == (^MTL.Resource)(T)`, `Q == (^MTL.Resource)(S)`, `R != nil && R == Q`, and `S->buffer() != nil && S->buffer() == T->buffer()`, handling standalone targets whose `rootResource()` is `nil` as well as nested views and buffer-backed aliases.

2. **`gpu.check_overlay` error mapping for `.Memoryless`, size mismatch, and unsigned extents — Resolved (`projected/design.md:47, 49-53`).**
   - Stage 3 validates `f.pixels` against the reserved extent and checks raw `NS.UInteger` `target->width()` / `target->height()` in `1..8192` and equal to `f.pixels` (`Bad_Input`) *before* narrowing or calling `gpu.check_overlay`.
   - Stage 5 checks target storage mode (`Shared`, `Managed`, or `Private`, explicitly rejecting `.Memoryless` as `Unsupported`) *before* calling `gpu.check_overlay`, eliminating the `.Memoryless -> .Unavailable` conflict in `gpu/pass.odin:64`.
   - Stage 6 checks unsigned source axes in `1..16384` before conversion (`Unsupported`), excludes `IOSurface` and shareable sources (`Unsupported`) while allowing framebuffer-only and `IOSurface`-backed drawable destinations, and enforces common class checks (`!isSparse()`, `depth() == 1`, `arrayLength() == 1`, `mipmapLevelCount() == 1`, non-`Untracked` hazard tracking, no views/heap/buffer backing) uniformly as `Unsupported`.

3. **Normative `Error` codes and guard precedence — Resolved (`projected/design.md:29-53, 89`).**
   - Complete first-failure dispatch and preflight ordering is now specified for all 8 public entry points (`init`, `acquire`, `encode`, `cancel`, `submitted`, `complete`, `stats`, `destroy`) across all 16 error codes.
   - `cancel` with non-`NotEnqueued` recorded command explicitly returns `Pending` unchanged (`obs 0`, code `3`), matching `Projected.lean:66-75` (`cancel_refused`) and `lifetime.qnt:34-36, 127-134` (`cancelPendingTest`).
   - `init` failures (`Bad_Input`, `Device`, `Capacity`, `Exhausted`, `Allocation`, `Unavailable`, `Busy`, `Owner`, `Closed`), token failures (`Owner` then `Stale` then `Busy` before indexing), nil-data nonempty slices (`Bad_Input`), and `acquire` renderer-readiness checks (`Device`) are all pinned unambiguously.

4. **`Pass` inline owner-guard contradiction — Resolved (`projected/design.md:23, 35`).**
   - `Pass` stores inline `self: rawptr`, `thread: int`, and `state: rawptr`. Every entry checks nil `p`, all-zero `Pass`, `self != rawptr(p)`, and `thread != current_thread_id()` *before* dereferencing `state`, preventing use-after-free on copied handles after teardown. `destroy` zeroes `p^`.

5. **Replay harness alignment with `vendor/raven/quint-odin` and `verify.py` — Resolved (`projected/design.md:101-106`).**
   - Explicitly specifies `q.Driver(State, Expected, Action)` and `q.run_suite` from `vendor/raven/quint-odin/driver.odin` (avoiding `q.replay` and `q.run_cli`), strict key/range decoding, independent reconstruction of `pins` and `legal`, a tracking allocator rejecting leaks/bad frees, and the exact output line `Replayed <N> traces` required by `.riela/workflows/projected-pass/verify.py:76`.

6. **Mapped-write ordering vs `Unavailable` and `Stats` definitions — Resolved (`projected/design.md:37, 57-60, 113`).**
   - Mapped instance writes occur strictly *after* `gpu.begin_overlay` succeeds, so `Unavailable` performs zero mapped writes and zero counter changes while `Discard_Required` preserves actual mapped bytes, buffer reuse, and issued draw counts.
   - Logical resident buffer bytes is explicitly defined as `2 * capacity * 128` for the two fixed shared instance buffers (excluding cached depth, reference arrays, and padding), and `stats(p)` returns zero `Stats` with `Owner` or `Closed` on invalid/closed handles.

7. **Round 1 Non-Blocking Notes — Also Addressed:**
   - Enforces both `mipmapLevelCount() == 1` on sources and explicit `tex.sample(s, uv, level(0))` in MSL (`projected/design.md:53, 70`).
   - Requires `#+test` on every `*_test.odin` under `projected/` (`projected/design.md:111`).
   - Keeps all `controls.py` scratch copies and mutations inside the supplied fresh directory with CLI hooks on `replay` and `consumer` (`projected/design.md:106`).
   - Added `cancel_refused` in `projected/proofs/Projected.lean:66-75`, `cancelPendingTest` in `projected/lifetime.qnt:127-134`, and documented the synthetic `obs 0` in `Reserved` replay behavior (`projected/design.md:89`).

---

## Implementation Notes (Non-Blocking)

- Keep `projected/lifetime` completely free of `vendor:darwin/*` and `core:sys/darwin/*` imports so `darwin_imports.py . --portable projected/lifetime` and `deps.py projected/lifetime --forbid gpu --forbid metal` stay clean.
- Tag all Darwin production files in `projected/` with `#+build darwin` (or `*_darwin.odin`) and all `*_test.odin` files with `#+test` so both `darwin_imports.py` and `verify.py`'s `deps.py projected/consumer --require projected --require gpu --forbid-tests-under projected` succeed.
- Keep `projected/design.md`, `projected/proofs/Projected.lean`, and `projected/lifetime.qnt` byte-unchanged during implementation so `.riela/workflows/projected-pass/verify.py`'s contract-hash gate matches the proof stamp.
