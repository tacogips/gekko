# Review: Inline emphasis on one shaped line

**Verdict: Approved (`approved: true`)**

Audited the full diff (`f947f91..0582489`: `text/emphasis.odin`, `text/emphasis_test.odin`, `text/emphasis_ink_test.odin`, `text/emphasis_oracle_test.odin`, `text/emphasis/*`, and coordinator task wiring in `mise.toml`; zero modifications to any tracked baseline file under `text/`, `metal/`, `scene_paint/`, or `tests/`) and the fresh verification run (`.raven/text-emphasis-check.log`, `.raven/text-emphasis-check.90bl0k17/manifest.json`, `complete: true`, `overall_exit: 0`, 31/31 commands, 119/119 tests in debug, speed, and bare builds) against `.riela/workflows/text-emphasis/README.md`, `text/emphasis/design.md`, `text/emphasis/design-review.md`, prior `text/emphasis/review.md`, and baseline `text/styled.odin`, `text/raster.odin`, `text/line.odin`, `text/gpu_test.odin`, and `text/Styled.lean`.

Cross-checked the checkout sources directly against `.raven/text-emphasis-check.90bl0k17/`: `text/emphasis.odin`, `text/emphasis_test.odin`, `text/emphasis_ink_test.odin`, and `text/emphasis_oracle_test.odin` are byte-for-byte identical to `mut/baseline/text/`, `Emphasis.lean` differs from `lean/control/.../Emphasis.lean` only on the single mutated `limit_ok` bound line (`268435456` → `268435455`), `Emphasis.qnt` differs from `quint/group_ok.qnt` only on the single mutated `push` key line, `out/vectors-debug.txt` equals `out/vectors-speed.txt` (3,317 `OUT` rows), and `quint/scripts/*.obs` contains 112 trace files totaling 3,369 `OBS` steps.

## Resolution of all prior blocking findings

1. **Test assertions, mutation isolation, and live comparator controls — Resolved**:
   - Bold opaque width uses strict `w_em > w_up` (`text/emphasis_ink_test.odin:433`), caught by `mutant-weight` (`026-mutant-weight.log`: `opaque width 4 not above upright 4`, `8 not above 8`, `5 not above 5`).
   - Combining-mark ownership asserts exact pixel equality `et_same(&bold, &bolder)` (`text/emphasis_test.odin:1218`).
   - Direct-mode allocation count checks `total == want` where `want := 2 if (copy_mode || probe.scratch_bytes > 0) else 1` (`text/emphasis_test.odin:1294-1295`).
   - `MUTANTS["stale"]` (`text/emphasis/check.py:521-523`) is pure per-call inside `emph_style_at_stop` with no shared global state, runs under `-define:ODIN_TEST_THREADS=1` after a passing 3/3 `mutant-baseline` (`024-mutant-baseline.log`), verifies `MUTANT_TESTS[name]` and `Finished 3 tests`, rejects unrelated memory/validation diagnostics, and asserts `upright stem 0` is untouched (`027-mutant-stale.log` deterministically flags post-styled upright stems 2 and 4).
   - `check_comparators` (`text/emphasis/check.py:557-592`) reads the live Odin `vectors-{debug,speed}.txt` and `.obs` files immediately after baseline comparison passes, rejecting targeted single-field perturbations across all five vector families (`box w`, `proj mode`, `range err`, `unit err`, `union err`) and `trace cursor` in both debug and speed runs.
2. **Metal readback acceptance cases — Resolved**:
   - `emphasis_gpu_clipped_after_bitmap_destroy` (`text/emphasis_ink_test.odin:106-174`) clips horizontally and vertically through emphasized ink at 1x and 2x (requiring nonzero retained and excluded pixels on both sides of each cut).
   - `emphasis_gpu_negative_bearing` (`text/emphasis_ink_test.odin:43-102`) renders `"jT"` with varying translucent colors (`a = 0.5` oblique, `a = 0.75` bold+oblique) at 1x and 2x over transparent and opaque clears, verifies full BGRA readback within 2 bytes against `cpu_model`, and verifies left-of-pen overhang (`x < cut`) under full, left, and right clips.
   - `emphasis_gpu_readback` (`text/emphasis_ink_test.odin:742-843`) exercises both `{.Bold}` (verifying zero slant `<= 0.25` and bold coverage gain) and `{.Bold, .Oblique}` on readback.
   - All three Metal tests destroy `Line` before `upload` and call `bitmap_destroy` before `render_one`, with `MTL_DEBUG_LAYER=1` confirmed active (`Metal API Validation Enabled` in `015-odin-test-debug.log`, `016-odin-test-speed.log`, and `017-odin-test-bare.log`).
3. **Shaping, ligature, RTL, and linear-oracle tests — Resolved**:
   - `Et_Snap` (`text/emphasis_test.odin:133-231`) snapshots per-glyph native run index, font pointer, glyph ID, position, and UTF-16 index alongside `table` byte/unit prefixes, `stops`, primary/secondary `carets`, `hits`, `metrics`, `ct_line`, and `font`.
   - `emphasis_ligature_owner` (`text/emphasis_test.odin:1470-1498`) confirms a single-glyph native ligature (`len(before.glyphs) == 1`) and splits style inside `[0,1)` vs `[1,2)` at all three scales without altering pixels or shaping.
   - `emphasis_rtl_owner` (`text/emphasis_test.odin:1501-1543`) confirms descending UTF-16 indices in a nonzero-offset Hebrew run (`a.run > 0`, `a.x > b.x > 0`) and verifies visual right-to-left pixel ordering under color/flag swap at all three scales.
   - `text/emphasis_oracle_test.odin` cross-checks `emph_cursor_style`, `emph_style_at_unit`, and `emph_style_at_stop` (with shared hint across ascending, descending, repeated, nonmonotone, low-surrogate, negative, end-sentinel, `max(int)`, and >2,000 pseudorandom queries) against an independent linear scan, and directly tests `emph_union` edge/overflow cases.
4. **Alpha, ink, and validation acceptance cases — Resolved**:
   - `emphasis_alpha_masks` (`text/emphasis_ink_test.odin:848-898`) compares full-bitmap BGRA channels within 2 bytes against two independent single-strike `CT.LineDraw` masks for common and varying opacity, upright and oblique bold, at 1x, 2x, and 1.25x1.5, asserting both solid overlap and singly-covered fringe pixels on each side.
   - `emphasis_transparent_neighbor` (`text/emphasis_ink_test.odin:925-941`) verifies a transparent override preserves adjacent oblique+bold overhang across the caret boundary.
   - `emphasis_alpha_rules` (`text/emphasis_ink_test.odin:676-700`) covers `{.Bold}`, `{.Oblique}` (`a = 0.5`), and `{.Bold, .Oblique}` (`a = 0.5`) on multicolor emoji `"😀"`.
   - `emphasis_ink_edges` (`text/emphasis_ink_test.odin:901-922`) verifies bold-only first stem (zero slant, weight gain, unchanged upright neighbor) and oblique last stem; `emphasis_overhang_matches_reference` (`text/emphasis_ink_test.odin:539`) includes leading descender `"jgy"`.
   - `emphasis_validation_matrix` (`text/emphasis_test.odin:1009-1140`) covers destroyed `Line`, nonempty runs on `""`, `-Inf` channels and scales, whitespace-only `"   "`, and combined-error precedence (unready line before bad inputs, bad scale/default before oversized geometry).
5. **Lean theorems and vectors — Resolved**:
   - `text/emphasis/Emphasis.lean` now proves `default_gap`, `collapsed_style`, `projected_endpoints`, `segs_mem`, `segment_membership`, `flags_bit`, `plan_agrees`, `Tiled`, `goBlocks_tiled`, `blocks_tiled`, `le_ceil`, `scratch_bound`, `reject_dimensions`, `reject_bytes`, and `strike_contained`. `.raven/raven lean prove` audited 83 theorems across 147 declarations (`007-lean-prove.log`, 0 warnings, only `propext`/`Classical.choice`/`Quot.sound`), and the proof control verified `limit_ok` fails with a single expected type mismatch (`Emphasis.lean:155`, `029-control-theorem-mutant.log`).
   - `text/emphasis/Vectors.lean` emits 3,317 unique rows across all 7 families (`box: 520`, `grp: 1368`, `proj: 153` with `mode`, `flags: 11`, `range: 1176`, `unit: 9`, `union: 80`), all matched in both debug and speed.
6. **Quint invariants and transition coverage — Resolved**:
   - `text/emphasis/Emphasis.qnt` maintains an independent `styles`/`emitted` partition (`partition(styles, flush)`) verified by `group_ok`, and `life_ok` folds `destroy` from `{ ...live0, pix: prior_owner }`.
   - `check.py` verifies two Quint invariant mutants (`quint-mutant-group_ok` and `quint-mutant-life_ok`, `013` and `014`) with exact ITF witness checks, enforces full coverage of all 6 operations (`begin_run: 867`, `push: 278`, `finish: 280`, `abort: 265`, `rasterize: 731`, `destroy: 836`) and all 6 fault sites (`1: 115`, `2: 112`, `5: 96`, `6: 94`, `7: 55`, `8: 110`), and records them in `manifest.json`.
7. **Documentation accuracy — Resolved**:
   - `implementation.md`, `optimization.md`, and `tests.md` accurately report scope, deviations, historical vs fresh runs, and proof/replay limits without claiming unexecuted results.

## Fresh verification summary (`.raven/text-emphasis-check.90bl0k17`)

- **Toolchain & host**: Apple M4 (32 GiB), macOS 26.5.2 (25F84), Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0`, Quint `0.35.0`, local `.raven/raven`.
- **Closure & external consumer**: `deps.py` reported strictly `['metal', 'text']` before and after build (`006`, `018`); `tests/imports` passed (`019`); external consumer built with `-vet -o:speed`, printed `emphasis consumer: ok` (`020`, `021`), and linked only `/System/Library/Frameworks/{CoreFoundation,CoreGraphics,CoreText,Foundation}` and `/usr/lib/libSystem.B.dylib` (`022`); negative compile rejected private `text.emph_box` (`023`).
- **Tests & diagnostics**: 119/119 tests passed in `odin-test-debug` (`015`), `odin-test-speed` (`016`), and `odin-test-bare` (`017`) under `-vet`, `-define:ODIN_TEST_TRACK_MEMORY=true`, `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, and `MTL_DEBUG_LAYER=1` (`Metal API Validation Enabled` present, 0 leaks, 0 GPU/memory errors).
- **Measured timings (`031-bench-run.log`, 10 warmups / 100 samples, 2x2) & work counts (`015`, `work-counts.txt`)**:
  - `normal` (71 stops, 1 native run, 71 glyphs, 6 spans, 8 strikes/draws, 213 lookup steps, 0 B scratch, 1 bitmap / 169,760 B): Ordinary `36.5/39.2 µs`, Styled `51.3/52.2 µs`, Flags_Clear `44.4/45.1 µs`, Emphasized `51.6/52.8 µs` (med/p95).
  - `dense` (68 stops, 1 native run, 68 glyphs, 68 spans, 102 strikes/draws, 204 lookup steps, 0 B scratch, 1 bitmap / 179,040 B): Ordinary `36.6/37.3 µs`, Styled `125.5/130.4 µs`, Flags_Clear `116.5/186.8 µs`, Emphasized `188.2/306.5 µs`.
  - `japanese` (34 stops, 1 native run, 34 glyphs, 12 spans, 18 strikes/draws, 102 lookup steps, 0 B scratch, 1 bitmap / 160,480 B): Ordinary `29.4/31.6 µs`, Styled `44.2/45.0 µs`, Flags_Clear `55.3/135.1 µs`, Emphasized `74.8/190.2 µs`.
  - `mixed` (47 stops, 13 native runs, 48 glyphs, 30 spans, 44 strikes/draws, 238 lookup steps, 96 B scratch, 1 bitmap / 132,096 B): Ordinary `58.1/102.7 µs`, Styled `74.5/85.4 µs`, Flags_Clear `80.6/189.6 µs`, Emphasized `210.0/558.5 µs`.
- **Proof & replay limits**: Lean proves exact-rational and pure-model properties assuming valid line tables and native measurement containment (not binary-search code, IEEE rounding, Core Text, allocator internals, or Metal). Quint checks 12 directed scripts plus 100 seeded 32-step traces (`seed=12345`), covering exercised histories only.

## Non-blocking notes

- `check_test_log` (`text/emphasis/check.py:434`) strips `Metal API Validation Enabled` before scanning for error keywords rather than asserting its presence; in this run the marker is confirmed present in all three Odin test logs (`015`, `016`, `017`).
- As documented in `implementation.md`, `styled.odin` and `raster.odin` were intentionally left untouched rather than refactored for generic sharing, eliminating baseline regression risk at the cost of small duplicated validation/plan helpers checked byte-for-byte against `rasterize_styled`.
- Per `.riela/workflows/text-emphasis/README.md`, full repository integration (`mise run test`) remains with the coordinator.
