# quad_store tests

Status: **sources reviewed and extended, nothing executed.** In this session the harness required
approval for `odin`, `python3`, `mise` and `.raven/raven`, and none was granted, so no build, test, proof
or model run happened. This is not a passing result. The coordinator must run the commands below.
Failing or missing output is a failure; do not loosen a check to get it green.

## Commands (repository root)

```
mise run build:raven
mise exec -- python3 -B quad_store/check.py
```

`check.py` prints its evidence directory (`.raven/quad_store.<id>/`) at the start and at the end, and
`.raven/latest-quad_store` points to it. Complete logs, binaries, oracle, actuals, ITF traces,
control copies and `manifest.json` stay there. Read `logs/` there on a failed gate. A required
log is incomplete without its exit status.

Single pieces, for diagnosis only (the gate remains the evidence). Run them with the flags
`check.py` uses (`-vet`, both `-o:none` and `-o:speed`, `MTL_DEBUG_LAYER=1`,
`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `-define:QUAD_STORE_TEST_HOOKS=true`, `-define:ODIN_TEST_THREADS=1`).
The oracle tests also need `QUAD_STORE_CASES`, `QUAD_STORE_ORACLE` and `QUAD_STORE_ACTUALS`, which
only `check.py` can produce.

## What each test file proves

| File | Evidence |
| --- | --- |
| `oracle_test.odin` | Production `sat_double`, `clamp_limit`, `size_check`, `grow_plan`, `range_plan`, `box_ok` and upload chains equal the rows Lean evaluates from `Bounds.lean`, byte for byte. |
| `independent_test.odin` | Record bits against an integer-only round-to-nearest-even converter (extents above 2^53, double-rounding discriminator, exhaustive small boxes); signed zero; layout and slot read from `metal/shaders.metal`; span offsets are multiples of 256. |
| `store_test.odin` | Error precedence, growth and `Delta` counters, every injected candidate failure and reuse failure, empty and nil data, device limits (small, odd, zero, negative), rejected reads with zero native calls, encoder device rejection, warm paths with zero heap allocations, idempotent destroy. |
| `parity_test.odin` | Real BGRA8 readbacks at 1x and 2x: byte-exact equality with the immediate `gpu.emit_quads` for ordered overlapping spans, reversed order (must differ), fractional clips, misses, counts around 127/128/129, nonzero 8-aligned offsets behind sentinel padding with an independent draw between spans, plus an analytic CPU painter (exact coverage, at most one step of blend rounding) and Y orientation. Exact native calls per span are checked. |
| `readback_test.odin` (added in review) | An application scissor set before `encode` survives it and clips exactly; growth between scenes keeps parity and rebinds the new buffer (capacity `305 * 32`, acquired 2, released 1) and reuse afterwards; a failed growth (`Nil_Buffer`) leaves zero drawable records, the encode is rejected with no native call, every pixel stays the clear color, and the retry succeeds. |
| `replay/` | Directed and random Quint ITF traces replayed through the production operations (state, counters, effects, results). |
| `consumer/`, `consumer_runner/` | An external client that imports only `gpu` and `quad_store`, with hooks off, reads back at 1x and 2x, and reports `CONSUMER ok=1 outstanding=0 code=0`. |

## Review changes in this pass

* Added `readback_test.odin` and registered it in `check.py` (`EXPECTED_FILES`, reviewed `IMPORTS`).
  The test count is derived from the sources, so `Finished N tests` follows automatically.
* Added two controls to `MUTANTS`, applied to private copies after a passing baseline:
  `stale-live-readback` (drop the `s.live = 0` in `upload`) and `encode-sets-scissor` (the store
  changes the scissor). Anchors were checked by hand against `store.odin`: each occurs exactly once.
* Production sources were not changed.

## Cross-checks done by reading (not by running)

* `gpu.emit_quads`, `gpu.quad_pixel_box`, `gpu.restore_full`, `gpu.unified_memory`, `m.PIXEL_FORMAT`,
  `m.Renderer` fields and `Quad_Constants` have the signatures and fields the tests use.
* `metal/shaders.metal` contains every string `independent_record_layout_matches_the_shader` searches
  for, and contains no `base_instance` identifier.
* Production `upload` clears `live` before any guard past storage, releases the rejected candidate once,
  keeps the old buffer and reports zero `Delta` on every failure path.
* `store.odin` and `checks.odin` do not mention `HOOKS` or Raven, as `check_hygiene` requires.

## Not verified

Everything dynamic: compilation under `-vet`, all `@(test)` results, Metal validation output, the
Lean proof and `omega` steps, Quint typecheck and traces, mutation outcomes (the diagnostic strings
the controls look for were never seen in real output), the dependency checks and `otool -L`.
No second physical GPU exists, so encoder rejection from another device uses a fake
comparison-only identity (`test_set_encoder_foreign`). No benchmark was run or claimed.

## Retry 4 status (quint-check)

Last executed run: `.raven/quad_store.bk4sxf61`. Every gate before `quint-check` passed (builds at
`-o:none` and `-o:speed`, consumer, otool, dependency and negative checks, Lean prove/olean/driver).
`quint-check` failed with QNT101 for the built-in names `fail` and `enabled`; the model now uses
`failed` and `opEnabled`. A read-through of `lifecycle.qnt` found no other built-in redefinition
(`init` and `step` are the intended action names). This is a static check only.

The tester could not run `mise`, `.raven/raven` or `python3` (approval not granted), so nothing after
`quint-check` has executed: directed `quint run`, `quint simulate`, the Odin replay, the tests with
1x/2x readbacks, and the mutation controls. Production, proofs and check.py were not changed.

Reproduce, from the repo root:

    mise exec -- python -B quad_store/check.py > .raven/quad_store-check.log 2>&1

then read `.raven/quad_store-check.log` and the newest `.raven/quad_store.<id>/logs/`.

## Retry 5 review (replay build fix)

Last executed gate: `.raven/quad_store.6gmrbqed`, `replay-build-none` failed (log
`logs/046-replay-build-none.log`) on `i64` vs `int` in `replay/main.odin` and on the disabled dynamic
literal. Both are fixed in source (`i64(MTL.PrimitiveType.TriangleStrip)`, `#+feature dynamic-literals`).
This session could not execute `odin`, `python3` or `mise` (approval required, not granted), so the fix is
**unverified by execution**. By reading: `m.Renderer`/`gpu.Renderer` are the same type, `Renderer_State`
has `.Draining`, `Test_Event_Kind` has exactly the six cases the switch handles, and the `q.Model`
fields match `vendor/raven/quint-odin/replay.odin`. No further compile error was found by reading.
Still never executed: replay traces, Odin tests, oracle comparison, readbacks at 1x/2x, mutation controls.
Next: `mise exec -- python3 -B quad_store/check.py`, then the newest `.raven/quad_store.<id>/logs/`.

## Retry 6 review (replay-missing-bind-event control)

Last executed run: `.raven/quad_store.widucj0d` (log `.raven/quad_store-check.log`). Build, proof, Quint,
replay and test gates passed; control `replay-missing-bind` failed because deleting the real
`setRenderPipelineState` aborted in the Metal debug layer (exit -6) before the replay could report.
`check.py` now uses `replay-missing-bind-event`, which removes only the `trace(.Bind_Pipeline, ...)`
line in `store.odin`; the real bind stays, so Metal stays valid, and `replay/main.odin` `scan_effects`
sees no `Bind_Pipeline` event (`s.eff` short by one, expected `field eff`). Read by inspection only:
the removed text is unique in `store.odin` (line 299) and `Bind_Buffer`/`Draw` ordering checks run
after it, so the diagnostic needle `field eff` is still expected to appear.

This session was denied `mise exec -- python -B quad_store/check.py` (approval not granted), so
nothing after that control was executed: `replay-encoder-device` and the end-of-gate checks are
unverified. Production, proofs and the model are unchanged.

Reproduce from the repo root:

    mise exec -- python -B quad_store/check.py > .raven/quad_store-check.log 2>&1

then read `.raven/quad_store-check.log` and the newest `.raven/quad_store.<id>/logs/`. No benchmark
was run or claimed.
