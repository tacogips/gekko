# pixel_buffer implementation

The [independent review](review.md) records the final successful run after these development notes. Run `mise run verify:pixel-buffer` on a Metal-capable Mac to repeat it.

## Latest retry (2026-12-16)

The coordinator's latest complete log, `.raven/pixel-buffer-check.log`, reached the Quint
mutation control after passing the preceding stages, then failed because the control treated
ITF `#bigint` values as JSON numbers. `check.py` now recognizes and writes the actual ITF
integer representation. A targeted replay against that run's `pressureTest` trace passed:
the clean replay exited 0, the falsified slot exited 1 with the predicted `tk.s` mismatch at
step 3, and the extra-field mutation exited 1 with the predicted decode error. The complete
targeted log is `.raven/pixel-buffer-targeted/result.log` (exit 0).

The full retry exited 1 at the required host-model check because this sandbox denies
`sysctl`; see `.raven/pixel-buffer-implementation-run.log` and the manifest under
`.raven/pixel-buffer-20261216-081813-61832/`. A separate native mutation attempt built its
clean consumer successfully but the Metal fixture could not initialize in this sandbox;
it exited 1 before mutation, logged in `.raven/pixel-buffer-native-mutations.log` and
`.raven/pixel-buffer-20261216-081841-62476/`. These are not passing gates. The coordinator
must rerun the full check, repair any remaining failures, and run `mise run test` after
integration. Prior passing stage results predate this retry and do not establish a full pass
for the current files.

## Status

Verified by the command node in earlier rounds (artifact `.raven/pixel-buffer-20261216-072754-87152/`): odin tests
(debug and speed), deps closures, Lean proof (`428 declarations, 195 theorems`, standard axioms only), vector
comparison, Quint directed and random replay, consumer under Metal validation, benchmark and 11 decision mutation controls.
That run was rejected in review round 1 (`review.md`, seven blocking findings B1–B7).

**Round-3 update.** The coordinator's attempt-18 run (`.raven/pixel-buffer-20261216-075602-29036/`, log `.raven/pixel-buffer-check.log`,
now clean text with no NUL bytes, so B1 holds) got through static stages, `decisions` tests (debug) and compiled the
whole `pixel_buffer` package: 16 of 17 tests passed under `MTLDebugDevice`/`MTLDebugCommandBuffer`. The single failure was
`test_non_bgra_formats_rejected`: macOS refuses `CVPixelBufferCreate` for 32RGBA with IOSurface and Metal-compatibility attributes
(`could not create a synthetic buffer of format 0x52474241`). Fix in `source_test.odin:make_format_buffer`: when the IOSurface-backed
create fails, fall back to `CVPixelBufferCreateWithBytes` over a static scratch array (no surface). The format gate runs before any surface
decision, so the expectation (`Format`) is unchanged. I could not rerun `check.py` in this worker session (command approval refused),
so everything after `test-pixel_buffer-debug` remains **unverified**: speed tests, deps/otool gates, Lean, vectors, Quint, replay, consumer,
mutation controls and benchmark have not yet run against the round-2 code. Expect further first-contact failures there; the coordinator's log is authoritative.

**Round-4 note.** The attempt-19 retry carried the same failure as attempt 18 (`test_non_bgra_formats_rejected`, log
`.raven/pixel-buffer-check.log`). I re-read `source_test.odin:make_format_buffer`: the `CVPixelBufferCreateWithBytes` fallback is present
and both foreign declarations exist (`source_test.odin:15-16`), so that fix is in the tree and no further source change was made. Running
`check.py` was refused again in this session (command approval), so the fix and every stage after `test-pixel_buffer-debug` are still
**unverified by me**. The coordinator's next `verify` run is authoritative.

**Round-2 edits (this document's subject) were written without execution.** Every shell command that compiles or
runs code (`odin`, `python3`, `lean`, `quint`, `otool`, even `sed`) required approval that was not granted in this
worker session, so all changes below were made with Read/Write/Edit only. Expect first-contact compile errors in
Odin, Lean and Quint. Unchecked commands are listed at the end.

## Files (all under `pixel_buffer/`)

| File | Role |
|---|---|
| `decisions/decisions.odin` | Pure reducer shared by production, vectors and replay: `plan_layout`, `apply`, state/effect ledger, invariants. |
| `decisions/*_test.odin` | Layout boundaries, 16-slot scan, saturation, failed-init epoch burn, ledger, precedence, seeded walk. |
| `api.odin`, `cv.odin`, `draw.odin`, `draw.metal`, `pool.odin` | Public API (`init`, `acquire`, `draw`, `cancel`, `poll`, `destroy`), private CoreVideo/IOSurface imports, Direct and Copy paths, pool, tickets, generations, retain-until-GPU-complete, cache flush. |
| `source_test.odin`, `pool_test.odin`, `benchmark_test.odin` | In-package native tests with fault injection; benchmark gated by `-define:PIXEL_BUFFER_BENCH=true`. |
| `consumer/`, `probe/` | External public-API acceptance with pixel oracles; production-only link probe. |
| `Decisions.lean`, `vectors/` | Audited proofs and executable vector rows; Odin vector printer over the same keys. |
| `lifecycle.qnt`, `replay/` | Independent Quint reducer, 8 directed tests, guided random exploration, strict ITF replay of the production reducer. |
| `check.py` | Fail-closed foreground runner. |

## Round 2: response to review.md

**B1 log corruption.** `check.py` no longer opens `.raven/pixel-buffer-check.log`. It writes its own log to
`<artifacts>/check.log`, prints every line to stdout (which `verify.py` redirects into the coordinator log) and
prints the artifact and manifest paths first and last.

**B2 production defects.**
- `CVMetalTextureCacheCreate` with a nonnil out-value on error: released once (`cache_made`/`cache_released`
  count the real +1 even on the failure path). Test seam `faults.cache` simulates exactly that.
- Allocation classification: new init obligation codes `6` (texture attribute dictionary or `CV_RETURN_ALLOCATION_FAILED`)
  and `7` (`RenderPipelineDescriptor` allocation) map to `Allocation`, with acquired prefixes 2 and 3
  (`init_fail_prefix` in `decisions.odin`, `failPrefix` in `Decisions.lean`, `failPrefix` in `lifecycle.qnt`). Codes 1–5 are unchanged. Replay accepts `failAt` 0..7.
- Pipeline B rollback now counts pipeline A's creation and release (`pipelines_made`/`pipelines_released` are bumped inside `make_pipelines`).
- `draw_preflight` also requires `gpu.owns_texture(r, lease.texture)` (Device).
- Counters are atomic (`atomic_add_explicit`/`atomic_load_explicit`, relaxed); a snapshot is not a cross-field cut. `faults` remains a single-threaded test seam.
- `CF_NUMBER_SINT64` renamed `CF_NUMBER_NSINTEGER` (review note).

**B3 native tests (in `pool_test.odin`, `source_test.odin`, `consumer/`).**
New in-package tests: `test_direct_lease_identity` (wrapper Get pointer, source/texture IOSurface IDs, plane 0, device),
`test_owner_ids_and_wrong_pool` (second live pool, same-address reinit owner ID differs, old ticket Owner),
`test_wrong_thread_rejected` (spawned thread: acquire/poll/cancel/draw/init/destroy all Owner),
`test_nested_busy_inside_cv_release_callback` (a real `CVPixelBufferCreateWithBytes` release callback calls `poll` and `destroy` while guarded; both Busy),
`test_non_bgra_formats_rejected` (real 32RGBA and 32ARGB), `test_init_allocator_failure_and_ledger` (failing `mem.Allocator` and tracking allocator),
`test_target_aliasing_rules` (real render-capable CV textures on shared and distinct IOSurfaces, texture view, buffer-backed texture, zero saved ID, plain positive controls first, driven through `draw_preflight`),
`test_draw_rejections_preserve_target_and_slot` (Ready-slot bad alpha, self alias, submitted command `Phase`, target pixels read back unchanged),
`test_encoder_device_mismatch_ends_once` (Device, one begin and one end, slot Ready). `test_init_destroy_and_fault_prefixes` gains cache-attribute, CV allocation and descriptor cases.
`test_acquire_faults_roll_back` gains mismatched texture device and IOSurface cases (Direct) and device (Copy).
Consumer: alpha 0/128/255 in both modes and alpha-0 preservation now run on Direct and Copy, non-square bilinear scaling on both,
Ready-slot `Alpha(5)` is `Input`, real 32RGBA is `Format`, and `MEM stage=after_destroy` is sampled between pool destroy and fixture destroy.
Texture-view aliasing needed Metal access, so it is covered in-package rather than through the public API.
Not covered: target axes 0 and 16385 (Metal cannot create them; the pure range check is covered by decisions tests), and unobservable heap aliases.

**B4 validation evidence.** `test_metal_validation_classes`, the consumer and the probe print
`VALIDATION device_class=… command_class=…` from `object_getClass`/`class_getName`. `check.py` requires an `MTLDebug*` device class
in every `MTL_DEBUG_LAYER=1` run (package tests, probe, consumer, debug and speed) and fails on validation diagnostics
(`failed assertion`, `validation error/failure/warning`, `[MTLDebug… selector]`) in any of those logs.

**B5 gates.** `deps.py` runs on `decisions`, `pixel_buffer`, `probe`, `consumer`, `vectors`, `replay` with `--forbid-tests-under .`
and the exact directory closure asserted per entry. `otool -L` is matched against the exact eight libraries
(frameworks by name, never by prefix; `vectors` and `replay` only `libSystem.B.dylib`). External tools are built and run in debug and speed.
Visibility probes cover four C symbols and eleven private Odin declarations, each after a passing positive probe, and require the diagnostic to name the symbol.

**B6 vectors and replay.** Keys are deduplicated and generated with `dfail=5`, `cmd=3/4`, `u64` max axes, `pitch=65537`, `L` and `L+1`,
`failAt` 6 and 7, saturated generations and systematic cross products; the run requires all 23 statuses among transition rows,
asserts the required axes exist in the key set, and runs the vectors binary in debug and speed (outputs must be identical and equal to Lean).
Quint `step` is now state-guided (weighted by the chosen slot's phase) so submit, completion, abandonment, reuse, full, import failure,
GPU error and stale/owner/duplicate rejections occur; `replay` prints `EDGES …` and counts empty traces. `check.py` requires every
edge counter nonzero in both the directed and random sets, `poll Ok` at least once, 100 traces, at least 4000 steps, zero empty traces,
and identical debug and speed replay output.

**B7 mutation controls and benchmark.** Beyond the 11 decision controls there are: `vector-layout-span` (mutant vectors binary versus the
Lean rows; first divergence row and values predicted by a Python oracle with the weakened guard), `quint-falsified-slot` (B's acquisition ticket
slot falsified in the directed trace; exact `step N action acquire kind STATE_MISMATCH` and the single `field tk.s: expected 0 actual 1`),
`quint-extra-field` (extra `fx` field is a strict `DECODE` failure), `shader-rb-swap` (`draw.metal` returns `.bgra`; consumer
`direct_pixels_exact FAIL bad=<N>` with N computed independently from the pattern formula) and `pool-dropped-release`
(`CFRelease(lease.input)` removed; `copy_backing_released_once FAIL released=0`). Each runs an equivalent clean pass first on the same tree path
and flags and records the baseline input digest in the log and manifest. Mutants live in `.raven/pixel-buffer-*/mutant-*` checkout views
(symlinks to every other top-level entry plus a private copy of `pixel_buffer`); the production tree is never edited.
Benchmark `COUNTS` is per path and excludes warmup (Direct must show zero locks, uploads and bytes and one mapping per frame; Copy one lock, unlock, upload and
exactly `frames × logical bytes`). `HARDWARE` now carries depth, pitch, span, host model, OS version, SDK, compiler flags and validation state
(supplied by `check.py` through `-define`), and the gate rejects `unknown` values.

## Deviations and limits

- Lean and Quint model two slots. Capacities 3..16 are covered only by Odin unit tests.
- Lean proof scope is as before (non-blocking note 1): no new theorem was added for `wf` preservation or unrelated-slot preservation. `failPrefix` is new and is covered by the existing `bal_same` trace-level balance proof, but that proof is not re-elaborated here.
- Non-blocking note 3 (gate before `observe_command`) was not changed.
- The `faults` seam is global and non-atomic; only single-threaded in-package tests set it.
- `mise.toml` is outside `pixel_buffer/`; the coordinator wires `mise run test`.

## Unchecked commands (coordinator must run)

```
mise run build:raven
mise exec -- python -B pixel_buffer/check.py        # everything below, fail-closed
.raven/raven lean prove pixel_buffer/Decisions.lean  # re-elaborates failPrefix/failStatus proofs (most likely first failure)
.raven/raven quint check pixel_buffer/lifecycle.qnt  # new guided step action
odin test pixel_buffer -vet -strict-style -warnings-as-errors -collection:gekko=. # debug and -o:speed, MTL_DEBUG_LAYER=1
mise run test
```

Likeliest first-contact failures, in order: Lean elaboration of `failStatus`/`failPrefix`; Metal binding method names used only by
`test_target_aliasing_rules` (`newTextureViewWithPixelFormat`, `newBufferWithLength`, `Buffer.newTextureWithDescriptor`);
Quint syntax in the new `step`; the exact text of replay failure lines asserted by the Quint mutation controls
(`step N action … kind …`, `field F: expected E actual A`, as printed by `vendor/raven/quint-odin/driver.odin:print_failure`);
whether the odin test runner passes through `fmt.printfln` output of `test_metal_validation_classes`.

## Round-4 update (attempt-20 failure)

Attempt 20 (`.raven/pixel-buffer-20261216-075936-33016/`) passed all static, Lean, vector, Quint, replay and `probe-debug`
stages. `consumer-debug` then reported `CASE reject_nonplanar_non_bgra FAIL status=Input` and died with exit -5. Cause: the
test helper `make_other_format` could not create an IOSurface-backed 32RGBA `CVPixelBuffer`, returned nil, `acquire` rejected the
nil source as `Input`, and the consumer then called `CFRelease(nil)`, which traps (SIGTRAP, exit -5). This was a defect in the test
fixture, not in the importer.

Fix (consumer only, `consumer/source.odin`, `consumer/main.odin`): `make_other_format` tries IOSurface-backed 32RGBA, then 32ARGB,
then plain-memory 32ARGB (always creatable). All are nonplanar and not 32BGRA, so the expected status is `Format`. The case now
asserts the buffer was created, and only releases a non-nil buffer.

Unchecked in this turn: the shell refused `odin` execution, so the fix is unverified. The coordinator must re-run
`mise run test` / `pixel_buffer/check.py`. If a later consumer case fails, the artifact directory logs name it.
