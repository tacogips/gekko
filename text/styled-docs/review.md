# Styled Text Review (Round 2)

## Verdict

**APPROVED (0 blocking defects; all 3 Medium Round-1 test gaps closed, 0 production or proof regressions)** — The Round-2 test-only delta closes every Medium coverage gap from Round 1 (`encode_composite` with styled sprites, observed native ligature with internal color split, and intra-run RTL color split) plus the validation-before-shortcuts, fragmented combining-marks, zero-on-error tightening, and handoff-accuracy items. All focused verification checks that were blocked in the Round-2 test worker shell were executed independently in the foreground on macOS Metal under Odin `dev-2026-12` and passed on the first run: `odin check text -no-entry-point -vet` (exit `0`), `odin test text -vet -out:.raven/styled-tests` (**88/88 passed**, 25/25 styled tests, zero Odin allocator leaks), the 5 new Round-2 tests isolated (**5/5 passed**), and `.raven/raven lean prove text/Styled.lean` (exit `0`, 53 theorems, core Lean axioms only).

Production code (`text/styled.odin`, `text/raster.odin`) and the Lean 4 proof (`text/Styled.lean`) have zero byte changes since approved commit `e84ece1`. No existing tests or assertions were weakened, and no defects requiring coordinator triage were found.

## Scope & Delta Compliance

- **Delta vs `e84ece1`:** `git diff e84ece1 -- text/styled.odin text/raster.odin text/Styled.lean mise.toml` is empty. Round-2 edits are confined strictly to `text/styled_test.odin` (+393/-2 lines), `text/styled-docs/tests.md`, and `text/styled-docs/implementation.md`. (`.riela/workflows/styled-text/prompts/` carries coordinator workflow prompt edits untouched by this review.)
- **No weakened checks:** All 83 pre-existing tests are preserved; `styled_oversized_geometry_is_too_large` (`text/styled_test.odin:852`) and `styled_every_allocation_failure_unwinds` (`text/styled_test.odin:933`) were tightened from `styled_zero(&bm) || bm.pixels == nil` to full `styled_zero(&bm)`.
- **Platform & hygiene:** macOS AppKit/Metal and Odin `dev-2026-12` only; no GUI launches, no git writes, no `mise.toml` or dependency edits, all test binaries and logs written strictly under `.raven/`.

## Independent Verification Evidence

All commands were executed in the foreground from `/Users/taco/gits/tacogips/gekko` with complete stdout/stderr logs saved under `.raven/`.

| Check | Command | Final Exit Status | Complete Log Path | Result |
| --- | --- | --- | --- | --- |
| Odin toolchain | `odin version` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/styled-review-r2-odin-version.log` | `odin version dev-2026-12-nightly:709b1cf` |
| Package static check (`-vet`) | `odin check text -no-entry-point -vet` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/styled-review-r2-check.log` | Clean (no errors or warnings) |
| Focused package tests (`-vet`) | `odin test text -vet -out:.raven/styled-tests` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/styled-review-r2-tests.log` | **88/88 passed** in 512.045 ms (83 baseline + 5 new; 25/25 styled tests); memory tracking enabled, zero Odin allocator leaks |
| Round-2 tests isolated (`-vet`) | `odin test text -vet -out:.raven/styled-tests-r2-only -define:ODIN_TEST_NAMES=styled_split_inside_confirmed_ligature,styled_rtl_split_inside_one_run_follows_visual_order,styled_validation_precedes_every_shortcut,styled_fragmented_marks_line_has_bounded_work,styled_encode_composite_matches_two_pass_and_model` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/styled-review-r2-new-only.log` | **5/5 passed** in 885.686 ms; zero Odin allocator leaks |
| Focused Lean proof & axiom audit | `.raven/raven lean prove text/Styled.lean` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/styled-review-r2-lean.log` | `axiom audit ok: text/Styled.lean (102 declarations, 53 theorems, only propext/Classical.choice/Quot.sound)` |

## Disposition of Round-1 Review Findings

| Round-1 Finding | Severity | Round-2 Resolution | Status |
| --- | --- | --- | --- |
| 1. `encode_composite` not exercised with a styled sprite | Medium | `styled_encode_composite_matches_two_pass_and_model` (`text/styled_test.odin:1595-1688`) + `styled_render_path` (`:1512-1563`) compare fused `encode_composite` against standalone `metal.encode_quads` + `encode` on private Metal targets with aligned blit readback across 3 scales (`1x`, `2x`, `1.25x × 1.5x` via `scale_for_target`) × 5 cases (transparent clear with two sprites, opaque clear with translucent overlap, clip through ink, and quads under sprites over transparent and opaque clears). Asserts byte-exact parity (`diff == 0`, reporting mismatch count and max channel delta) over the entire image (including untouched pixels), matches `cpu_model` within 2 on quad-free cases, verifies line/bitmap lifetime independence (`line_destroy` before `upload`, `bitmap_destroy` before render), and confirms red/blue/green pixels reach the target. | **Closed** |
| 2. Ligature test did not confirm ligature formation or internal-boundary indivisibility | Medium | `styled_split_inside_confirmed_ligature` (`text/styled_test.odin:1352-1405`) probes 9 macOS font families for `"fi"`/`"fl"` at 64 pt, requires `styled_native_glyphs(&l) < len(cand)` (failing rather than skipping if none ligates), and tests both `{{1, len(text), S_BLUE}}` over `S_RED` default and mirror `{{0, 1, S_BLUE}}` over `S_RED` default at all 3 scales. Because `line.stops` has grapheme stops at `0, 1, 2`, both calls take the multi-color `draw_styled_runs` path (`plan.multi_color == true`), verifying byte-exact equality with uniform `rasterize` (`ref_r` / `ref_b`), zero blue pixels on the inner split, and unchanged `Line` snapshot (`snapshot_same`). | **Closed** |
| 3. RTL visual-order test did not split colors inside one RTL run | Medium | `styled_rtl_split_inside_one_run_follows_visual_order` (`text/styled_test.odin:1411-1441`) styles `"abc שלום def"` at 40 pt across all 3 scales, coloring logically first `'ש'` red and last `'ם'` green with blue default. Verifies premultiplied output, identical geometry, presence of both colors (`r_n > 0 && g_n > 0`), strict right-to-left visual separation (`r_lo > g_hi`), and strict reversal (`g_lo > r_hi`) when red and green are swapped. | **Closed** |
| 4. Minor assertion tightness & edge-case coverage gaps | Low | Tightened `styled_oversized_geometry_is_too_large` (`:852`) and `styled_every_allocation_failure_unwinds` (`:933`) to full `styled_zero(&bm)`. Added `styled_validation_precedes_every_shortcut` (`:1446-1473`, verified NFD `"e\u0301x"` bytes `65 cc 81 78`, testing NaN on collapsed mark with opaque/clear default, out-of-range/continuation/overlap with clear default, and reversed identical color). Added `styled_fragmented_marks_line_has_bounded_work` (`:1477-1507`, verified NFD `"ae\u0301b"` × 400 = 1200 runs with adjacent repeated `{S_RED, S_RED, S_BLUE}`, verifying work counters and pointer-vs-copy byte equality). Remaining non-blocking residuals noted below. | **Substantially Closed** |
| 5. Handoff documentation verification status stale | Low | Both `text/styled-docs/tests.md` and `text/styled-docs/implementation.md` accurately report baseline `e84ece1` status and the worker's unexecuted Round-2 commands. Final Round-2 foreground execution evidence is recorded in this review. | **Closed** |

## Audit of Round-2 Additions (`text/styled_test.odin`)

- **NFD encoding verified:** Inspected raw UTF-8 bytes of lines `1448` (`"e\xcc\x81x"`) and `1478` (`"ae\xcc\x81b"`); both genuinely contain decomposed U+0301 combining acute accents (not precomposed NFC `é`), so `[1, 3)` is a true collapsed mark-only range and the fragmented line genuinely exercises combining marks.
- **Resource lifetimes in new Metal helper (`styled_render_path`, `:1512-1563`):** Uses `NS.AutoreleasePool` with `defer pool->drain()`, private `.RenderTarget` texture and 256-byte-aligned readback buffer with `defer release()`, `blit_and_read` completion check, and scoped `defer` destruction for `fx`, `two`, `fus`, and `model_*` inside `styled_encode_composite_matches_two_pass_and_model`. Zero allocator leaks observed across all 88 tests.
- **Production & proof parity:** `text/styled.odin`, `text/raster.odin`, and `text/Styled.lean` are unchanged from approved commit `e84ece1`; all Round-1 functional, validation, ownership, bounded-work, and Lean proof correspondence conclusions remain valid and re-verified.

## Non-Blocking Notes (Informational Only)

1. **`styled_opacity_common_and_varying` tolerance (`text/styled_test.odin:316`):** Still uses `±2` channel tolerance (intentionally untouched by the worker since `odin` could not be run in that shell to validate `±1`). Non-blocking.
2. **Defensive non-empty guard in `styled_split_inside_confirmed_ligature` (`text/styled_test.odin:1363, 1393`):** Checks `styled_native_glyphs(&l) < len(cand)` and `blue_px == 0` without also asserting `styled_native_glyphs(&l) > 0` or `red_px > 0`. On macOS, Core Text produces a real 1-glyph ligature with ink for the candidate fonts, so the test genuinely exercises the ligature path; tightening to `1 <= g && g < len(cand)` and `red_px > 0` is optional.
3. **Delegated allocation check (`text/styled_test.odin:1296`):** `styled_delegated_paths_unwind_on_allocation_failure` still checks `bm.pixels == nil` rather than `styled_zero(&bm)` (pre-existing, non-blocking).

## Summary of Audited Contract Areas

| Area | Status | Notes |
| --- | --- | --- |
| Public API & file scope | **Pass** | Unchanged since approved `e84ece1`; Round-2 edits confined to `text/styled_test.odin` and `text/styled-docs/` |
| Functional parity & shaping | **Pass** | Verified on device including confirmed `fi`/`fl` native ligature indivisibility and intra-run RTL visual color order |
| Adversarial validation & bounds | **Pass** | Validation-before-shortcuts (transparent/collapsed) and fragmented combining-marks bounded work verified |
| Lean 4 proof correspondence | **Pass** | `.raven/raven lean prove text/Styled.lean` exit `0` (53 theorems, core axioms only); unchanged from `e84ece1` |
| Ownership & allocator unwinding | **Pass** | Full `styled_zero(&bm)` on error enforced; zero leaks across 88/88 tests |
| Real offscreen Metal & `encode_composite` | **Pass** | Fused `encode_composite` byte-identical (`diff == 0`) to two-pass `encode_quads` + `encode` across all 3 scales × 5 cases, matching `cpu_model` |
