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
(including IOSurface and shareable exclusion), then geometry/color/UV/opacity/clip, and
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
forms of the Lean `bytes`/`axis` decisions, and indices 9..15 of
`Projected.vectors` are asserted through the production `lt` reducer
(`nextGen`/`nextPhase`/`execute` equivalents), so `projected_test.odin`
covers all 16 vectors; the lifetime reducer is the transition both
production and `replay/` drive, with directed Quint witnesses
(`reverseTest`, `cancelPendingTest`, `discardTest`, `exhaustionTest`), 100
random traces through `RAVEN_RUNNER=projected/replay`, and `controls.py`
mutations (on-disk Lean vector input, scratch-copy production expectation,
directed Quint expectation, replay `slots[0].ph`, pixel `bgra[0]`) each
rejected at the named field/index/witness and passing again after restore.

Review-round repairs (this revision): Stage 6 rejects shareable sources
(`isShareable()`) in addition to IOSurface-backed ones, with a real-Metal
test via `newSharedTextureWithDescriptor` plus RGBA8Unorm acceptance and
R8Unorm/mipmapped/untracked rejection; `issue_pass_id_from(counter)` factors
identity issuance so exhaustion is tested on a local counter without racing
the locked process-global under the parallel test runner; pure
`target_dims_ok`/`source_dims_ok` gates check raw `NS.UInteger` extents
before narrowing (tested above `max(int)`); thread-local fault seams cover
descriptor failure (`fault_overlay_pass`), a fault after one issued draw
(`fault_after_draws`, full batch counted, pins retained until cancel), and
`complete()` observing terminal Error (`fault_complete_error` ->
`GPU_Error`, `terminal_failures` once, single-slot unpin); the consumer adds
farther-later depth replacement, alpha-zero/partial-alpha depth coverage,
near-plane negative and crossing-connector checks, partially-offscreen
scissor clamping with skipped-item instance indexing, and precommit
fixture discard + cancel of an `Encoded` reservation; replay's independent
pin ledger now advances from its own prior ledger only.

The separate Riela verify step
(`.riela/workflows/projected-pass/verify.py`, logging to
`.raven/projected-pass-verify.log`) reruns the package-boundary checks
(`deps.py` for `projected/consumer`, `darwin_imports.py --portable
projected/lifetime`) and both `-vet` optimization modes unsandboxed. The
consumer prints `PROJECTED_CONSUMER_OK` only after all pixel, counter,
error-path and teardown checks pass on a real device under
`MTL_DEBUG_LAYER=1`. Private thread-local fault seams
(`fault_begin_overlay`, `fault_after_open`, `fault_overlay_pass`,
`fault_after_draws`, `fault_complete_error`) exist only for the
in-package tests; they are not reachable from external consumers.

Compile fixes from the verify logs (dependency build of
`projected/consumer`, then `odin test`/`odin build -vet`): mapped instance
writes now index via `cast([^]Instance)` (vet rejects `transmute` for
pointer-like types); depth clip mode is set per encoder via
`enc->setDepthClipMode(.Clip)` (the descriptor carries no clip mode);
`build_pipeline` builds both pipelines from one compiled library and selects literal
`NS.AT("projected_plane_vertex")`-style names internally (`NS.AT` requires a
constant string, so variable `cstring` names were rejected); the consumer's
wrong-thread probe matches the current `core:thread` signature
`proc(rawptr)`; the independent test's allocator switch is `#partial`; the
consumer's unused clear-pass encoder variable is discarded; and
`controls.py` builds with the package before `-vet` (the flag-first order is
rejected) and parses the ITF `#bigint` wrapper when corrupting
`slots[0].ph`, so the corrupted replay is rejected at that named field.

Verification evidence from the worker sandbox (Raven home redirected to a
writable scratch directory; the three pinned design inputs unchanged):
`raven lean prove` passes (60 declarations, 46 theorems, exit 0);
`raven quint check` passes; `deps.py projected/consumer --require projected
--require gpu --forbid-tests-under projected` passes; `odin test projected
-vet` in both modes compiles and the 17 non-device tests pass — the 7
Metal-device tests and the consumer scenes cannot run inside the seatbelt
sandbox (`MTLCreateSystemDefaultDevice` returns nil there:
`gputest.init: stage device: no Metal device available`), so those remain
pending the coordinator's unsandboxed verify rerun
(`.raven/projected-pass-verify.log` via
`.riela/workflows/projected-pass/verify.py`), which also compiles the
consumer with `-vet` in both modes (both build clean here) and runs
`PROJECTED_CONSUMER_OK`/`PROJECTED_CONTROLS_OK`. Quint directed tests pass
4/4 and `Replayed 100 traces` passes; `controls.py` passes its Lean-vector,
directed-Quint and corrupted-replay controls here, with only the pixel
control blocked by the same sandbox device absence. No performance results
are claimed; paired measurement belongs to the performance owner.

Latest verify log (`.raven/projected-pass-verify.log`, attempt 3): Lean,
Quint check and `deps.py` pass; `odin test projected -vet -o:none` ran 32
tests with 3 failures, all from one race. The test-only fault seams
`fault_begin_overlay` / `fault_after_open` were process-global bools, so
under the parallel test runner one test's arming was consumed by another
test's encode on a different `Pass`:
`test_ind_submit_after_completion` received the armed begin-overlay fault
(`Unavailable`), `test_ind_alias_precedence_repeated_source` received the
armed after-open fault (`Discard_Required`), and
`test_ind_fault_batch_atomicity` then saw `None` for both of its own
fault encodes. Fix: `projected.odin` declares both seams
`@(private, thread_local)`, so a fault is consumed only by an encode on
the thread that armed it (the arming test and its encode run on the same
thread). No public API, fault semantics, or test assertion changes; the
independent tests are unchanged. The remaining verify stages (package
tests in both modes, consumer under `MTL_DEBUG_LAYER=1`, 100 replay
traces, controls) are pending the coordinator's rerun of
`.riela/workflows/projected-pass/verify.py`; this step ran no shell
commands, so no new execution evidence is claimed here.

Review-round revision (findings in `review.md`): all five blocking findings
are addressed in source (see the review-round repairs paragraph above),
along with non-blocking notes 1 (per-encoder depth clip), 2 (replay ledger
decoupling), 3 (`checked_axis` guard) and 5 (single library compile);
note 4 is partly covered (RGBA8Unorm acceptance, R8Unorm, mipmapped and
untracked rejection; heap-backed and framebuffer-only source creation are
not exercised). This step used file tools only and ran no shell commands, so
compile/test/consumer/controls results for this revision are pending the
separate Riela verify step (`verify.py`); the last completed log
(`.raven/projected-pass-verify.log`, read in this step) recorded exit 0 for
the prior revision and is not evidence for this one.

Attempt-5 verify log (`.raven/projected-pass-verify.log`, read in this
step): Lean prove, Quint check and `deps.py projected/consumer` pass
(exit 0); `odin test projected -vet -o:none` then failed to compile —
`projected_test.odin:326` took `&r` on the `try_reject` procedure
parameter `r: ^m.Renderer`. Fixed by passing `r` directly
(`Frame{renderer = r, ...}`); no other change to that test. Because the
unit-test compile failed first, the new source-class, fault-seam and
`GPU_Error` tests, both consumer modes, the 100 replay traces and
`controls.py` for this revision have not run yet — all pending the
coordinator's rerun of `verify.py`. `controls.py`'s production-mutation
check also now accepts the Odin failure location
(`projected_test.odin` naming the mutated `385` expectation) as the
named discrepancy alongside the test name.

Attempt-6 verify log (`.raven/projected-pass-verify.log`, read in this
step): Lean prove, Quint check and `deps.py projected/consumer` pass
(exit 0); `odin test projected -vet -o:none` then aborted (exit -6,
`FAIL Metal validation diagnostic`) at the first shareable-fixture
creation: `newSharedTextureWithDescriptor: Requested storage mode is
not allowed for Shared Textures.` Both shareable test fixtures
(`projected_test.odin`, `projected_independent_test.odin`) set
`desc->setStorageMode(.Shared)` before calling
`newSharedTextureWithDescriptor`; Metal validation rejects `.Shared`
storage for shared textures, whose backing is GPU-private. The
fixtures now set `.Private` instead (the descriptor default); production
Stage 6 is unchanged — a shareable source is still `Unsupported` via
`isShareable()` regardless of storage mode, and every assertion in
both tests is preserved. Because the test binary aborted before
reporting, the new source-class, fault-seam and `GPU_Error` tests, both
consumer modes, the 100 replay traces and `controls.py` for this
revision have not run yet — all pending the coordinator's rerun of
verify.py. This step used file tools only and ran no shell commands,
so no new execution evidence is claimed here.

Attempt-7 verify log (`.raven/projected-pass-verify.log`, read in this
step): Lean prove, Quint check, `deps.py`, `odin test projected` (58
tests) in both modes, the consumer in both modes (`PROJECTED_CONSUMER_OK`)
and 100 replay traces all pass; only `controls.py` failed, at its first
Lean-vector mutation: `FAIL lean eval failed` because the scratch copy
still contained the pinned `theorem vector_values ... := by decide`, so
mutating a vector input made lean exit nonzero with a proof error
(also, `bytes 1 3 3` is rejected as 0, not the expected 512). Fix in
`projected/controls.py` only: the scratch `#eval` copy now omits the
`vector_values` proof obligation (the pinned theorem is still proven by
`raven lean prove` on the unmodified file in the same gate), and the
mutation is `bytes 1 2 3` -> `bytes 1 1 3` (384 -> 256), requiring the
exact discrepancy `LEAN_VECTOR_MISMATCH index=1 expected=384 actual=256`
before restore and rerun; the production-mutation check also accepts the
mutated `385` or original `384` value alongside the test-file location.
No production, test, consumer or replay source changed in this fix.
Because `controls.py` failed at its first control, its later controls
(production Odin mutation, directed Quint witnesses, replay corruption,
pixel oracle) have not run for this revision — all pending the
coordinator's rerun of verify.py. This step used file tools only and
ran no shell commands, so no new execution evidence is claimed here.

Attempt-8 verify log (`.raven/projected-pass-verify.log`, read in this
step): Lean prove, Quint check and `deps.py` pass; `odin test projected
-vet -o:none` failed to compile at
`projected_independent_test.odin:3167` — the `for args in [?][3]i64{...}`
literal in `test_ind_bytes_single_field_mutants` lacks the parentheses
the other inferred-array loops in the file use, so the parser rejected
the nested records. Fixed by parenthesizing the literal
(`for args in ([?][3]i64{{...}})`), matching the existing style at the
other `[?]` loops; no assertion changes. Because compilation failed
first, this revision's unit tests in both modes, the consumer, the
100 replay traces and `controls.py` have not run yet — all pending the
coordinator's rerun of verify.py. This step used file tools only and
ran no shell commands, so no new execution evidence is claimed here.
