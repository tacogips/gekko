# Surface verification

The [approved review](review.md) audited all 62 commands. The Lean audit
covered 58 theorems. Both Odin build modes checked 57,730 decision rows,
ran 19 unit tests and replayed 11 directed and 100 random Rust Quint
traces. The ten negative controls detected the intended changes.

## Reproduce

Run `mise run test:surface` from the repository root.

The gate is fail-closed. It writes its manifest and logs under a unique `.raven/surface-check.*`
directory. It runs `-vet` with `-o:none` and `-o:speed`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`,
`MTL_DEBUG_LAYER=1`, `-define:SURFACE_TEST_HOOKS=true` and `ODIN_TEST_THREADS=1`. Quote the exit status and
manifest path when it is run. A single test can be run by adding `-define:ODIN_TEST_NAMES=gekko_surface.<name>`.

## What was added (tests and gate only)

| Addition | Independent oracle | Defect it catches |
| --- | --- | --- |
| `native_hash_oracle` in `surface_test.odin` | Closed-form `hash_rgba(x, y)`, unrelated to production and to the corner pattern. Every pixel of 17x9, 9x17, 33x3, 3x33, 1x1 and 64x40 targets is its own 1x1 quad on the producer's borrowed `gpu.Encoder`. The window destination is read back by `getBytes`, and every `probe` is compared too. | Any shift, flip, transposition or clamp error away from the corners, and quad batching errors on frames over one batch. |
| `native_reuse_overwrites` | Pattern frame, then a uniform clear of a different color on the same texture. Both the composed destination and every `probe` must equal the new clear. | A load action that keeps old contents, and stale pixels surviving reuse. The earlier reuse cases repeated an identical pattern and could not see this. |
| Control `shader-x-shift` in `check.py` | Mutates `composite.metal` to read x+1. `native_hash_oracle` must fail with a `destination ... pixel (` diagnostic. | Shows the hash oracle detects a horizontal shift that the corner-only pattern could miss in the interior. |
| Control `clear-to-load` in `check.py` | Mutates `att->setLoadAction(.Clear)` to `.Load` in `surface.odin`. `native_reuse_overwrites` must fail with `stale pixels survived`. | Shows the reuse test is not vacuous. |
| `check.py` control count | Now 10 (was 8). Test count is derived from the `@(test)` tags, so the new tests are included automatically. | |

Both mutation anchors are exact strings that occur once (`apply_once` fails the gate otherwise).
