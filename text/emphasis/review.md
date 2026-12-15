# Review: Inline emphasis on one shaped line

**Verdict: Rejected (`approved: false`)**

Audited the full diff (`text/emphasis.odin`, `text/emphasis_test.odin`, `text/emphasis_ink_test.odin`, `text/emphasis/*`; `git diff` against baseline `13b73ae` is empty for all tracked files) and the fresh verification run (`.raven/text-emphasis-check.log`, evidence directory `.raven/text-emphasis-check.6r2kjqb1/`, `manifest.json` `complete: true`, `overall_exit: 0`, 29 commands, 109/109 tests in debug/speed/bare) against `.riela/workflows/text-emphasis/README.md`, `text/emphasis/design.md`, `text/emphasis/design-review.md`, baseline `text/styled.odin`, `text/raster.odin`, `text/Styled.lean`, `text/styled_test.odin`, and `text/gpu_test.odin`.

## What passed cleanly

- **Baseline preservation and package closure**: Zero modifications to tracked baseline files (`Color_Run`, `rasterize`, `rasterize_styled`, `line.odin`, `painter.odin`, `metal/`, `gpu/`, `gputest/`). Production closure (`deps.py`) is strictly `['metal', 'text']` before and after build, `tests/imports` passes, `otool -L` on the consumer links only `/System/Library/Frameworks/{CoreFoundation,CoreGraphics,CoreText,Foundation}` and `/usr/lib/libSystem.B.dylib`, and the negative compile rejects `text.emph_box`.
- **Core production implementation (`text/emphasis.odin`)**: Validation precedence, raw flag bit mask (`mask 3`), `emph_plan` projection/delegation, `emph_box` pre-conversion edge guards (`abs(edge) < 1e7`), LIFO resource unwinding (`Scratch` -> `Draw_Ctx` flush/release -> `Space` release -> alpha sweep -> `bm^ = out` publication), and per-strike GState isolation match `design.md` and `design-review.md`.
- **Fresh execution baseline**: All 29 commands in `.raven/text-emphasis-check.log` completed with expected exits, `MTL_DEBUG_LAYER=1` (`Metal API Validation Enabled`), memory tracking (`ODIN_TEST_TRACK_MEMORY=true`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`), 0 Lean warnings/axioms across 33 audited theorems, 2,052 vector rows matched in debug and speed, and 112 Quint traces (3,369 steps) replayed cleanly.

## Blocking findings

### 1. False-positive test assertions and racy/weak mutation & control gates

1. **Bold opaque-width check allows zero increase (`text/emphasis_ink_test.odin:290`)**:
   - `testing.expectf(t, w_em >= w_up, "weight coverage: opaque width %d not above upright %d", w_em, w_up)` uses `>=` instead of `>`, passing even when bold does not widen the stem (contradicting its own error message and `design.md:128`: *"Require increased opaque stem width"*).
2. **Combining-mark ownership assertion is bypassed by width equality (`text/emphasis_test.odin:1053`)**:
   - `testing.expect(t, et_same(&bold, &bolder) || bold.width == bolder.width, "mark follows its base")` trivially succeeds via `bold.width == bolder.width` because both calls have `.Bold` (identical `emph_box` width), hiding any pixel/color mismatch if the mark does not inherit the base's style. Assert exact pixel equality `et_same(&bold, &bolder)`.
3. **Allocation-count check in direct mode accepts unbounded allocations (`text/emphasis_test.odin:1129`)**:
   - `total == (2 if copy_mode else 1) || (!copy_mode && total >= 1)` allows any `total >= 1` when `copy_mode == false`. Bound direct mode to `total == 1` (or `<= 2` only if Core Text returns a nil pointer, checked via `probe.scratch_bytes == 0`).
4. **Data race and weak isolation in `gate_mutants` (`text/emphasis/check.py:455-485`, `.raven/text-emphasis-check.6r2kjqb1/logs/025-mutant-stale.log`)**:
   - `MUTANTS["stale"]` injects an unsynchronized package-level global `emph_stale: Emphasis_Flags` while Odin runs the 3 tests on 3 concurrent threads. As a result, `upright stem 0` (the first stem, *before* any styled run) fails non-deterministically (`200 changed pixels` in `6r2kjqb1` vs `207` in `kedsxix2`). Make the stale-style leak per-call (e.g. inside `emph_draw_runs`/`Emph_Cursor`) or run mutant suites with `-define:ODIN_TEST_THREADS=1` so the leak deterministically hits the post-styled upright neighbor (stems 2 and 4) rather than racing across threads into stem 0.
   - `gate_mutants` only checks `if "Finished" not in log or needle not in log:` (`check.py:480`), without verifying that the specific named test `MUTANT_TESTS[name]` failed with its expected diagnostic and without rejecting unrelated memory/validation diagnostics in mutant runs.
5. **Synthetic comparator controls (`text/emphasis/check.py:488-512`)**:
   - The vector control feeds `compare_vectors` synthetic `OUT` rows built directly from Lean `rows` in Python rather than actual Odin output, and the trace control only calls `first_mismatch` on a copied Python dict instead of running `compare_traces` on observed `.obs` files after a clean baseline check.

### 2. Omitted Metal readback acceptance cases (`design.md:131`, `README.md:11`)

In `emphasis_gpu_readback` (`text/emphasis_ink_test.odin:589-673`):
1. **No clips through ink**: Omitted entirely (acknowledged in `implementation.md:58`), even though `text/gpu_test.odin:392-487` establishes the `metal.Rect` clip test pattern in the same package. Add clipped emphasized draws cutting through emphasized ink (including overhang) at 1x and 2x and verify retained vs excluded pixels against the CPU source-over model.
2. **Bitmap not destroyed before encoding**: `defer bitmap_destroy(&plain)` and `defer bitmap_destroy(&em)` (`text/emphasis_ink_test.odin:610-611`) keep both bitmaps alive until after `render_one`, never verifying `design.md:38,131` (*"Release line before upload and bitmap before encoding"*). Copy any reference pixels needed for `cpu_model` and destroy `plain`/`em` immediately after `upload` and before `encode`.
3. **No negative bearings, overhang, or translucent/varying alpha checks on readback**: Only opaque `RED` `"I I I I I"` is rendered on Metal (`alpha = 1.0`, no descenders/negative ink bearings), and line 670 checks `em.width >= plain.width && em.left <= plain.left` on the CPU `Bitmap` rather than verifying overhang and translucent/varying alpha composition on GPU readback pixels.

### 3. Omitted shaping, ligature, RTL, and linear-oracle tests (`design.md:127`, `README.md:7`)

1. **Incomplete shaping snapshot (`text/emphasis_test.odin:130-188`)**: `Et_Snap` omits native glyph IDs (`CT.RunGetGlyphs`), glyph positions (`CT.RunGetPositions`), run fonts (`CT.RunGetAttributes`), `line.table` prefixes (`bytes`/`units`), and derived selection endpoints required by `design.md:127`.
2. **No confirmed-ligature internal-split test**: `emphasis_shaping_stable` includes `"office fi ffl"` with stop-aligned runs, but never confirms a ligature formed (`CT.RunGetGlyphCount < scalar_count`) and never places a style boundary *inside* the ligature to prove the single glyph takes its lead source index's style without splitting ink (cf. `text/styled_test.odin:1353`).
3. **No intra-run RTL visual ownership, nonzero run offset, or synthetic-index linear-oracle tests**: Neither `emph_style_at_unit` nor `emph_cursor_style` (including its optimized RTL backward-step cursor fast path in `text/emphasis.odin:908-986` and `emph_style_at_stop` hint in `text/emphasis.odin:293-347`) is tested against a linear oracle over repeated, descending, nonmonotone, and invalid UTF-16 indices (low surrogates, end sentinel, negative, past end), nor is intra-run RTL visual ownership verified (cf. `text/styled_test.odin:659,1408`).
4. **Dead/untested helpers (`text/emphasis.odin:360,442`)**:
   - `emph_style_at_unit` (`text/emphasis.odin:360-377`) is unused in both production and tests (use it as a reference oracle against `emph_cursor_style` or test it directly alongside the cursor).
   - `emph_union` (`text/emphasis.odin:442-472`), hardened in the optimization pass for NaN-masking and nonfinite sums `ix + iw` / `iy + ih`, has zero direct unit tests or Lean vectors.

### 4. Omitted alpha, ink, and validation acceptance cases (`design.md:126,128,129`)

1. **Alpha (`design.md:129`, `text/emphasis_ink_test.odin:472-548`)**:
   - Does not compare full-bitmap channels within 2 bytes against independent single-strike masks composed via source-over (`1 - (1 - p*u)(1 - p*v)`) and common rounded multiplication (`u8(f32(v) * alpha + 0.5)`); currently checks only scalar `max_alpha` and one center pixel.
   - Omits mixed-opacity bold overlap / singly-covered fringe vs common-alpha checks, transparent override leaving neighboring italic/bold overhang visible (`design.md:24`), and oblique + translucent multicolor emoji checks.
2. **Ink (`design.md:128`, `text/emphasis_ink_test.odin:172-332,390-456`)**:
   - `stem_runs` omits a `{.Bold}`-only stem (never verifies bold-only coverage increase, zero slant on bold-only, or upright neighbor after bold-only) and never styles first/last stems in the stem suite.
   - `emphasis_overhang_matches_reference` uses `"Hello jgy fl"`, `"Typography Qy"`, `"日本語 jp"` — none starts with a descender glyph (e.g. `"jgy"`) at the left edge to actually place sheared below-baseline ink into negative-x overhang.
3. **Validation (`design.md:33,126`, `text/emphasis_test.odin:888-975`)**:
   - Omits destroyed `Line` (post-`line_destroy`), nonempty runs on empty text `""`, negative infinity (`-Inf`) channels and scales, whitespace-only visible emphasized line (`"   "`), and combined-error precedence cases (e.g. bad scale + oversized geometry, bad default + unready line).

### 5. Omitted Lean theorems and vector coverage (`design.md:82-84,98`, `README.md:9`)

1. **`text/emphasis/Emphasis.lean` omits required theorems from `design.md:82-84`**:
   - *Projection*: no theorem proving default gaps, no theorem proving collapse (dropped interval when `ceilStop ss r.lo = ceilStop ss r.hi` changes no stop), and no theorem proving agreement of `segs.any visible` and `visFlags (segs ...)` with scanning nonterminal stops (`ss.filter (· < L)`).
   - *Grouping*: proves `expand (blocks xs) = xs`, but omits theorems for positive lengths (`s < e`), contiguous boundaries (`e_i = s_{i+1}`, starts at 0, ends at `xs.length`), and unequal adjacent keys (`k_i ≠ k_{i+1}`).
   - *Bounds*: omits strike containment (`l ≤ x ≤ r ∧ b ≤ y ≤ t ∧ 0 ≤ k ≤ h ∧ 0 ≤ off ≤ d → l + min(0, h*b) ≤ x + k*y + off ≤ r + max(0, h*t) + d`), `ceilDiv` upper bound (`a ≤ ceilDiv a n * n`), safe scratch-count bound (`n ≤ MAX_BITMAP_BYTES / 8 → n * 8 ≤ MAX_BITMAP_BYTES`), and rejection outside dimension `[1, 16384]` and byte-cap `2^28` limits.
2. **`text/emphasis/Vectors.lean` omits required vector families (`design.md:82,98`)**:
   - Does not emit validated-range rejection cases, source-unit error cases, dispatch-mode decisions (empty/uniform/styled/emphasized), or `emph_union` edge vectors (including nonfinite sums `ix + iw`, `iy + ih`) for comparison against Odin.

### 6. Omitted Quint model invariants and transition coverage (`design.md:104,109,113`)

1. **`text/emphasis/Emphasis.qnt`**:
   - Does not track the current run's style history to independently partition it into maximal equal blocks and verify agreement with `g_spans`/pending (`design.md:104`).
   - `life_ok` checks `trace_ok(events, res)` only when `op == "rasterize"` (`Emphasis.qnt:211`), omitting prefix-fold validation of `destroy` starting from the preceding ownership state (`design.md:109`).
2. **Missing transition coverage reporting (`text/emphasis/check.py:237-257`, `manifest.json`)**:
   - `design.md:113` requires recording transition coverage alongside seeds, bounds, and replay counts; `check.py` records only trace counts and seed, with no per-operation or per-fault-site hit counts.

### 7. Stale handoff documentation (`implementation.md`, `optimization.md`, `tests.md`)

- `text/emphasis/implementation.md` still states no commands were executed and claims `CGContextConcatCTM` uses a local `foreign import` (`implementation.md:7,54`), whereas `text/emphasis.odin:1130` calls `CG.ContextConcatCTM` directly.
- `text/emphasis/optimization.md` cites an older run (`.raven/text-emphasis-check.kedsxix2`) and claims `Flags_Clear` beats `Styled` on all four lines (`-1.0%` on `japanese`), whereas the fresh verification run (`.raven/text-emphasis-check.6r2kjqb1`) measured `japanese` `Flags_Clear` at `59.0 µs` median (`42.5 µs` min) vs `Styled` `44.8 µs` median (`43.8 µs` min).
- `text/emphasis/tests.md` still states `"Status: NOT independently re-executed"` and leaves its own identified gaps unaddressed.
