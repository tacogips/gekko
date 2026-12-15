# Image Painter Review

## Verdict

**APPROVED** (`approved: true`).

All four blocking findings from the prior review have been resolved and verified in a fresh, complete run of `mise exec -- python -B images/check.py` (`.raven/images-check.log`, artifacts `.raven/images-ata_7oxz/`). Production code (`images/{types,upload,plan,painter}.odin`, `images/images.metal`), executable Lean proofs and vector correspondence (`images/Decisions.lean`, `images/vectors_test.odin`), same-package tests (`images/images_test.odin`), external Metal readback consumer (`images/consumer/{main,extra_cases}.odin`), and the acceptance gate (`images/check.py`) satisfy `images/design.md`, `AGENTS.md`, and `odin-package-design`.

## Verified Evidence Reviewed

- **Top-level log**: `.raven/images-check.log` (`exit 0`, `IMAGES CHECK PASSED`, seed `1`).
- **Artifact directory**: `.raven/images-ata_7oxz/` (`summary.json` timestamp `2026-12-15 19:02:49`, strictly newer than every file in `images/` and `images/consumer/`, newest source `images/tests.md` at `18:57:50` and `images/check.py` at `18:57:43`; `"failures": []`).
- **Tool versions** (`version-{odin,lean,python}.log`):
  - Odin: `odin version dev-2026-12-nightly:709b1cf`
  - Lean: `Lean (version 4.36.0, arm64-apple-darwin24.6.0, commit 611c117bfaf7b7ae1cfcf246ce6fba31e8f509e9, Release)`
  - Python: `Python 3.13.18`
- **Package boundary, dependencies, and visibility**:
  - Direct-import audit covers all non-test `images/*.odin` and all `images/consumer/*.odin`.
  - `deps-images.log`: exact closure `{images, metal}` (`exit 0`).
  - `deps-images-consumer.log`: exact closure `{images, images/consumer, metal}` (`exit 0`).
  - `otool-consumer.log`: links system libraries only (`/usr/lib/libobjc.A.dylib`, `/usr/lib/libSystem.B.dylib`, `CoreFoundation`, `CoreGraphics`, `Foundation`, `Metal`).
  - Public surface audit confirms exactly the 10 specified public declarations (`Error`, `Painter`, `Stats`, `Alpha`, `Draw`, `upload_rgba8`, `painter_create`, `painter_destroy`, `validate_draws`, `emit_draws`); all internal helpers, `SHADER_SOURCE`, `Image_Constants`, `MAX_DIM`, and `MAX_PITCH` are `@(private)`.
  - `visibility-ok.log` (`exit 0`) and all 7 `visibility-private-*.log` (`plan_draw`, `painter_create_impl`, `upload_layout`, `SHADER_SOURCE`, `Image_Constants`, `MAX_DIM`, `MAX_PITCH`, each `exit 1` with `'X' is not exported by 'images'` and no unrelated errors).
- **Lean proofs and executable correspondence**:
  - `lean-prove.log`: `.raven/raven lean prove images/Decisions.lean` with private `RAVEN_LEAN_OLEAN` (`exit 0`), `axiom audit ok: images/Decisions.lean (190 declarations, 118 theorems, only propext/Classical.choice/Quot.sound)`.
  - `lean-vectors.log`: `89,019` rows (`U: 9243`, `P: 81`, `D: 72`, `T: 36`, `G: 79587`).
  - Geometry vector coverage: `16,408` hits of `70,717` valid `G` rows (`23.2%`), `54,309` valid misses, nonzero hits in all `49 / 49` ordered config pairs, including `4,459` hits touching `(1, 3)` (`1.5x`) and `4,354` hits touching `(3, 5)` (`0.625x`).
  - Verified `cmp` byte-identity of `vectors.expected`, `vectors-none.out`, and `vectors-speed.out` (`89,019` rows each).
- **Builds and tests at `-o:none` and `-o:speed` with `-vet` and `MTL_DEBUG_LAYER=1`**:
  - `build-objects-{none,speed}.log`: `exit 0`.
  - `package-tests-{none,speed}.log` (`-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`): `10/10` tests pass at both optimization levels, evaluating all `89,019` vector rows, covering upload layout, identity/device guards, `NS.UInteger` dimension extremes, unclipped sampling invariance, clip/tie/adjacent-float rules, allocation freedom, and per-call creation/upload failure injection (`Hook`, steps `1..7` and `1..2`).
  - `build-consumer-{none,speed}.log` and `consumer-list-{none,speed}.log`: `exit 0`, all 19 required cases present.
  - `consumer-run-{none,speed}.log` (`--seed=1`): `19/19` cases pass, `1,214` expectations, `0` leaks (`Metal API Validation Enabled`). Separate encode timing logged (`118490 ns/call` `-o:none`, `162362 ns/call` `-o:speed` under `MTL_DEBUG_LAYER=1`).
  - `consumer-random-{none,speed}.log` (`--only=random_draws --seed=8`): `PASS`, `195` expectations, `0` leaks.
  - Hardware/simulation limits reported honestly (`HARDWARE Metal devices: 1`, single-device note pointing to forced-identity coverage; simulated terminal-error cleanup distinguished from GPU error injection). All three constructible `texture_common` fixtures (`Array`, `Multisample`, `Memoryless`) succeeded on hardware with no skip `NOTE`.
- **Mutation suite** (`mutant-*-{build,run}.log`):
  - Executed only after the clean baseline passed.
  - All 15 isolated mutants (`stride-tight-pitch`, `clipped-sampling-box`, `premultiplied-source-alpha`, `flipped-v`, `repeat-address-mode`, `destination-factor-one`, `no-scissor-restore`, `scissor-leak`, `nearest-filter`, `straight-source-factor-one`, `pipeline-never-rebound`, `texture-never-rebound`, `sampling-origin-floored`, `zero-clip-is-error`, `exact-tail-needs-padding`) rebuilt cleanly with `-vet` and failed in their named consumer case with the expected specific mismatch (`exit 1`).
- **Quint scope**: `images` introduces no frame tickets, refcounts, or stateful lifetime transitions (`Painter` holds two owned pipelines directly; `upload_rgba8` returns raw `^MTL.Texture`; `emit_draws` is stateless). Omitting Quint complies with `images/design.md:79`.

## Resolution of Prior Blocking Findings

1. **Private surface leakage (Resolved)**: `SHADER_SOURCE`, `Image_Constants`, `MAX_DIM`, and `MAX_PITCH` are marked `@(private)` and verified unexported by `check_visibility` (`visibility-private-*.log`).
2. **Lean-vs-Odin geometry vector sparsity (Resolved)**: `images/Decisions.lean` fixes the mod-6 pairing lock and adds positive-span, scale-relative, and centered sweeps across all 49 config pairs, yielding `16,408` hits (`23.2%`) including `4,459` at `(1, 3)` and `4,354` at `(3, 5)`, while `check_geometry_coverage` enforces both hit and miss floors.
3. **Fractional-scale Metal GPU readback (Resolved)**: `fractional_overlap` in `case_scaling_clipping_uv` exercises genuinely fractional anisotropic scales (`15x14` over `{10, 8}` = `1.5x` × `1.75x`, and `13x11` over `{8, 8}` = `1.625x` × `1.375x`), verifying oracle agreement, exact clipped-to-unclipped overlap equality, and untouched sentinel outside coverage.
4. **Empty-slice no-op bracketing and constructible/paired-fault guards (Resolved)**: `run_bracket` takes explicit `call_noop: bool` so `emit_draws` runs on `nil` between sentinel draws; `case_invalid_inputs` exercises real `Array`, `Multisample`, and `Memoryless` textures, `target_scale` overflow (`{1e-320, 8}` and `{8, 1e-320}`), and cross-stage paired-fault precedence.

## Non-Blocking Notes for Coordinator Follow-Up

1. **Second-pass texture checks in `emit_draws` (`images/painter.odin:281-286`)**: The second loop calls `check_draw` again instead of `plan_draw`, re-reading immutable Metal texture properties per draw. Correct and allocation-free, but switching the second pass to `plan_draw` is a straightforward micro-optimization if desired.
2. **Stale worker handoff headers (`images/implementation.md:6`, `images/tests.md:3`)**: Both docs retain top-of-file "nothing was executed" notices from restricted worker sessions even though the gate has now passed in `.raven/images-ata_7oxz/`.
3. **Minor consumer polish (`images/consumer/main.odin`)**:
   - `case_padded_upload` and `case_upload_exact_tail` overwrite CPU upload buffers with `0xAA` before draw and free via `defer delete(...)`; freeing immediately before draw would match `design.md:115` even more literally.
   - `case_stats` could additionally assert a narrow-box followed by full-box sequence (`scissor_sets == 2` with no trailing restore).
   - Callers of `render_check` return early before `defer frame_destroy(&frame)` on failure, printing a harmless leak count in failing mutant logs (`leaks=0` on all passing runs).
