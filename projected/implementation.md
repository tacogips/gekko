# Projected pass implementation

Reusable low-level Metal pass for ordered textured planes and depth-tested
connectors (macOS, Odin dev-2026-12). Implements `design.md` exactly; the
pinned inputs `design.md`, `proofs/Projected.lean` and `lifetime.qnt` are
unchanged. Work is confined to `projected/`; production imports only `gpu`,
`core`, `lifetime` and private `vendor:darwin/Metal` / Foundation bindings.

## Files

| Path | Role |
|---|---|
| `projected.odin` | Public API, handle/token dispatch, init/destroy unwind, acquire, cancel/submitted/complete, stats, Lean-corresponding checked decisions |
| `encode.odin` | Ordered preflight stages 1–7 and encoder execution (pins, fresh overlay descriptor with slot depth, mapped batch, per-item draws) |
| `shaders.metal` | Private MSL: plane (perspective UV, opacity, zero-alpha discard) and link vertices/fragments over the 128-byte instance ABI |
| `lifetime/lifetime.odin` | Pure phase/generation/pin reducer shared by production and replay; ceiling injected (u64 max production, 4 replay) |
| `projected_test.odin` | `#+test` in-package tests: Lean vectors, reducer, float/clip rules, zero handle, real-Metal lifecycle including both fault seams |
| `consumer/main.odin` | External Metal consumer on the gputest fixture (`--expect FILE` pixel oracle) |
| `replay/main.odin` | Typed `q.Driver`/`q.run_suite` ITF replay over the production reducer with an independently reconstructed pin ledger and legal predicate |
| `controls.py` | Independent controls in a fresh scratch directory (Lean vectors, directed Quint, corrupted replay, pixel oracle) |

## Public surface

`Pass` (inline `self`/`thread`/`state`, zero-init at a stable address,
thread-serialized), `Token`, `Frame`, `Plane`, `Segment`, `Stats`, `Error`
(None, Owner, Closed, Stale, Busy, Bad_Input, Empty, Capacity, Exhausted,
Device, Unsupported, Alias, Allocation, Unavailable, Discard_Required,
Pending, GPU_Error) and `init`, `acquire`, `encode`, `cancel`, `submitted`,
`complete`, `stats`, `destroy` with the signatures in `design.md`.

Guard precedence follows the design: nil/zero/copied/wrong-thread handles
(Owner/Closed) before any state is followed; token owner, then pass_id, slot
range and generation (Stale) before indexing, then phase (Busy); encode
preflight stages frame/slice shape, device and command evidence, reserved
extent and raw target extent, the extended alias scan over every source,
target storage/`gpu.check_overlay`/common texture class, source classes
(including IOSurface exclusion), then geometry/color/UV/opacity/clip, and
finally Empty when every scissor clamps empty. Errors leave the slot
Reserved with zero mapped writes and unchanged counters, except after the
encoder opens, where the slot moves to Discard and the full mapped batch and
any issued draws stay counted.

## Semantics

- Planes emit one triangle-list draw per nonempty clip in input order
  (corners 012, 023), perspective-correct nearest/clamp sampling at level 0,
  all channels multiplied by opacity, zero-alpha fragments discarded, and
  Always depth writes so the last contributing surface owns depth.
- Links then emit one-pixel lines in order with LessEqual and no depth
  writes; equal depth passes and earlier links never occlude later ones.
- Instances are written once per batch into per-slot mapped storage at
  `i×128` / `(p+j)×128`; no per-plane allocations or command buffers.
  Depth targets are cached per slot (Depth32Float, cleared to 1, DontCare
  store) and replaced only through a successful acquire at a new extent.
- Retirement polls the retained command itself: submitted accepts
  Committed/Scheduled/Completed/Error; complete retires on Completed
  (None) or Error (GPU_Error, counted once). Cancel of recorded work
  requires NotEnqueued evidence, else Pending unchanged. Pins (command,
  target, one retain per texture reference) release only on successful
  cancel or terminal retirement.
- Counters saturate with a sticky overflow flag; `submitted_current` and
  `submitted_peak` are exact gauges. Internal overwrite guards count
  `unsafe_reuse` and refuse (Busy before opening, Discard_Required after).

## Evidence and verification status

Executable correspondence: `checked_bytes`/`checked_axis` are the production
forms of the Lean `bytes`/`axis` decisions (vectors asserted in tests);
the lifetime reducer is the transition both production and `replay/` drive,
with directed Quint witnesses (`reverseTest`, `cancelPendingTest`,
`discardTest`, `exhaustionTest`), 100 random traces through
`RAVEN_RUNNER=projected/replay`, and `controls.py` mutations (Lean vector,
replay `slots[0].ph`, pixel `bgra[0]`) each rejected at the named field.

This step used file tools only: no shell commands were run, so builds,
tests, the Metal consumer, replay and controls are **unchecked here** and
remain pending the separate Riela verify step
(`.riela/workflows/projected-pass/verify.py`, logging to
`.raven/projected-pass-verify.log`), including the package-boundary checks
(`deps.py` for `projected/consumer`, `darwin_imports.py --portable
projected/lifetime`) and both `-vet` optimization modes. The consumer
prints `PROJECTED_CONSUMER_OK` only after all pixel, counter, error-path
and teardown checks pass on a real device under `MTL_DEBUG_LAYER=1`.
Private fault seams (`fault_begin_overlay`, `fault_after_open`) exist only
for the in-package tests; they are not reachable from external consumers.

Compile fixes from the first verify log (`.raven/projected-pass-verify.log`,
dependency build of `projected/consumer`): mapped instance writes now index
via `transmute([^]Instance)` instead of a single `^Instance`; the depth
descriptor leaves clip mode at the documented default `MTLDepthClipModeClip`
(0), because this Odin binding exposes no `setDepthClipMode` setter;
`build_pipeline` takes `cstring` function names for `NS.AT`; and the
consumer's wrong-thread probe matches the current `core:thread` signature
`proc(rawptr)`.

Remaining unverified-by-reading risks for the verify step: the other exact
Odin Metal selector spellings used once (`setDepthAttachmentPixelFormat`,
`setClearDepth`, `isSparse`, `heap`, `iosurface`, `hazardTrackingMode`),
nested-proc literal idioms, and line rasterization/perspective probe pixels
on the real device. No performance results are claimed; paired measurement
belongs to the performance owner.
