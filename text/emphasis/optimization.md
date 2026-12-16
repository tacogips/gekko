# Inline emphasis profiling baseline

The measurements below predate the dispatch extraction and extended proof and readback checks. See [tests.md](tests.md) for current coverage. The original pass covered independent inspection, profiling, targeted hardening, and verification of `rasterize_emphasized` in [text/emphasis.odin](../emphasis.odin) against [design.md](design.md), [design-review.md](design-review.md), and [review.md](review.md).

## Machine, Toolchain, and Measurement Setup

* **Hardware**: Apple M4, 32 GiB RAM (`hw.memsize = 34359738368`)
* **OS**: macOS 26.5.2 (Build 25F84)
* **Toolchain**: Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0` (`arm64-apple-darwin24.6.0`), Quint `0.35.0`, local `.raven/raven` CLI
* **Font**: macOS system UI font (`CT.FontCreateUIFontForLanguage(.System, 16, nil)`)
* **Benchmark lines** (all at `size = 16 pt`, `scale = 2x2`, shaping and upload outside timed region):
  * `normal`: 71 stops, 71 runs, 1 native run, 71 glyphs, style changes every 12 stops (6 spans, 8 strikes)
  * `dense`: 68 stops, 68 runs, 1 native run, 68 glyphs, style changes every stop (68 spans, 102 strikes)
  * `japanese`: 34 stops, 34 runs, 1 native run, 34 glyphs, style changes every 3 stops (12 spans, 18 strikes)
  * `mixed`: 47 stops, 47 runs, 13 native runs, 48 glyphs (Latin, Hebrew, Arabic, skin-tone/flag/standard emoji, combining mark), style changes every 2 stops (30 spans, 44 strikes)
* **Separation of metrics**: Timings come from the uninstrumented `-o:speed` binary (`text/emphasis/bench`, warmed with 10 warmups / 100 timed iterations in `check.py`, plus a 30-warmup / 300-iteration stability run). Work counts and allocated bytes come separately from `emphasis_work_report` (`Emph_Probe` enabled in `odin test text`).

## Audit Findings: Overflow, NaN, Bounds, and Ownership

1. **`emph_union` NaN-masking and nonfinite-sum ordering (`text/emphasis.odin`)**:
   * *Finding*: Previously `emph_union` computed `max(r, ix + iw)` and `max(t, iy + ih)` before checking finiteness of `advance`/`ascent`/`descent` and before checking finiteness of the sums `ix + iw` and `iy + ih`. If `advance` were `NaN` on a direct helper call with `iw > 0`, `max(NaN, rx)` could mask the `NaN`; `design.md` ("Ink and bounds") also requires rejecting nonfinite native components, negative sizes, and nonfinite sums *before* `min`/`max`.
   * *Fix*: Reject `!finite(advance) || advance < 0 || !finite(ascent) || ascent < 0 || !finite(descent) || descent < 0` at entry, and validate `!finite(rx) || !finite(ty)` on `rx := ix + iw` and `ty := iy + ih` before `min`/`max`.
2. **Signed index-length arithmetic, table-length invariants, and stop-cursor bounds (`text/emphasis.odin`)**:
   * *Finding*: `emph_validate` and `emph_draw_runs` checked `len(bytes) == total + 1` and `len(units) == total16 + 1`, `emph_style_at_unit`/`emph_draw_runs` did not check `len(em.table.bytes) == len(em.table.units)`, cursor helpers `emph_is_scalar_from` and `emph_stop_ceil_from` lacked `i >= 0` guards, and `emph_cursor_style` did not guard `si >= 0` and `si < len(stops)` across all three fast-path stop-index branches.
   * *Fix*: Rewrote the fast-path checks without `+ 1` addition (`len(bytes) - 1 == total` and `total16 >= 0 && len(units) - 1 == total16`), added `len(em.table.bytes) != len(em.table.units)` checks in `emph_style_at_unit` and `emph_draw_runs`, added `i >= 0` guards in `emph_is_scalar_from` and `emph_stop_ceil_from`, and added full `si >= 0` / `si < len(stops)` bounds guards on all three stop-cursor fast paths in `emph_cursor_style`.
3. **Checked bounds (`emph_box`)**:
   * Verified no overflow path exists: scale is checked first (`.Bad_Input`), operands next (`.Native`), `abs(edge) < 1e7` (which also catches `NaN` and `±Inf`) runs strictly before `int()` narrowing, dimensions are checked in `[1, 16384]`, stride `4 * w` is bounded by `65536`, and byte count is checked by division (`ht <= MAX_BITMAP_BYTES / st`) before multiplication. Verified against all 520 Lean `box` vectors.
4. **Resource lifetime and ownership (`emph_core`, `emph_draw_runs`)**:
   * Audited every exit path (`Space`, `Measure_Ctx`, `Geometry`, `Preflight`, `Pixels`, `Draw_Ctx`, `Scratch`, `Late_Mapping`, and success). `Measure_Ctx` is released before pixel allocation; `Scratch` is freed in `emph_draw_runs` defer before `Draw_Ctx` flush/release; `Space` is explicitly released after `Draw_Ctx` and before the CPU alpha sweep and `bm^ = out` publication; failed paths destroy private pixels via `bitmap_destroy(&out)` leaving `bm^` zeroed. Verified against all 112 Quint traces (3,369 steps) and `ODIN_TEST_TRACK_MEMORY=true` + `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` across all 109 tests.

## Profiling Breakdown and Optimization Decisions

### Phase Breakdown (Measured on Apple M4, `-o:speed`, median µs over 100 iterations after 10 warmups)

Measured with an isolated phase-timing copy of `text/emphasis.odin` (outside the repository tree; binary `.raven/opt-profile`):

| Case | Total (µs) | `validate` | `plan` | `measure+box` | `preflight` | `alloc+ctx` | `lookup+grp`* | `draw` | `flush+alpha` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `normal` (a=1.0) | 65.3 | 0.29 | 0.54 | 18.4 | 0.08 | 6.5 | 2.58 | 33.1 | 1.33 |
| `normal` (a=0.5) | 108.4 | 0.29 | 0.58 | 23.1 | 0.12 | 6.0 | 2.12 | 38.5 | 36.58 |
| `dense` (a=1.0) | 194.8 | 0.29 | 0.58 | 16.5 | 0.08 | 6.9 | 2.66 | 162.2 | 1.21 |
| `dense` (a=0.5) | 222.1 | 0.29 | 0.58 | 16.8 | 0.08 | 6.8 | 2.67 | 152.3 | 37.67 |
| `japanese` (a=1.0) | 75.5 | 0.25 | 0.29 | 15.4 | 0.12 | 4.6 | 1.00 | 51.5 | 1.29 |
| `japanese` (a=0.5) | 100.7 | 0.25 | 0.29 | 11.5 | 0.08 | 6.6 | 1.33 | 45.2 | 33.75 |
| `mixed` (a=1.0) | 166.7 | 0.42 | 0.38 | 17.7 | 0.17 | 5.6 | 4.96 | 133.0 | 1.12 |
| `mixed` (a=0.5) | 196.0 | 0.46 | 0.38 | 17.9 | 0.17 | 6.7 | 4.79 | 133.9 | 28.29 |

*\*Note: `lookup+grp` in the profiler includes per-glyph `time.tick_now()` timer overhead (~2–3 µs across 48–71 glyphs); actual uninstrumented Odin CPU time for `validate + plan + preflight + lookup + group` is ~2–3 µs total (< 4% of runtime).*

### What Dominates Runtime (Measured vs Theoretical)

* **Theoretical complexity** (from `design.md`): `O(R(log(S+2) + log(K+2)) + N + G(log(S+2) + log(K+2) + log(R+2)) + P)` plus native Core Graphics / Core Text drawing. With monotone/bidirectional/leading-gap cursors and the ASCII/BMP fast paths, sequential LTR, RTL, and leading-gap lines execute the Odin CPU lookups in `O(R + N + G)` with exact binary-search fallback on non-sequential jumps.
* **Measured reality**: 95–98% of wall time is spent inside Apple's native frameworks (`CT.LineGetImageBounds` in the 1×1 scratch context: ~15–18 µs; `make([]byte)` + `CG.BitmapContextCreate`: ~5–7 µs; `CT.RunDraw` + Core Graphics GState: 33–162 µs depending on span/strike count). For `alpha < 1`, the common-alpha pixel sweep adds ~28–37 µs across ~132–179 KB.

### Optimizations Retained and Added

1. **Leading-gap O(1) fast path (`emph_style_at_stop`) — Added in this retry**:
   * *Motivation*: On lines where the first emphasized run begins after a plain leading prefix (common in terminals and editors, e.g., 200 default glyphs followed by 100 trailing runs), `hint^ == 0` with `stop_byte < runs[0].from` previously fell back to a full `O(log R)` binary search on every glyph in the leading gap (`lookup_steps = 2,300` for 300 glyphs).
   * *Change*: Added `else if h == 0 { lo = 0; found = true }` inside the `runs[h].from > stop_byte` branch of `emph_style_at_stop`, since sorted runs guarantee `lo == 0` whenever `stop_byte < runs[0].from`. Preserved all mutant anchors untouched.
   * *Measured effect*: On the isolated 300-glyph / 200-leading-gap / 100-run fixture, reduced `lookup_steps` from **2,300 → 900 (-60.9%)** (exact 3.00 steps/glyph floor). Independently cross-checked `emph_cursor_style` against `emph_style_at_unit` over **30,800** randomized queries on mixed Latin/Hebrew/Arabic/emoji/combining text (ascending, descending, repeated, leading gaps, interior gaps, random jumps, out-of-range, and low surrogates) with **0 discrepancies**.
2. **RTL backward-step cursor fast path (`emph_cursor_style`, `emph_style_at_stop`) — Retained**:
   * *Change*: O(1) backward-step checks (`units[last_k - 1] == unit`, `stops[si - 1].byte_offset <= b && b < stops[si].byte_offset`, and `runs[h - 1].from <= stop_byte < runs[h].from`) with exact binary-search fallback for arbitrary jumps.
   * *Measured effect*: Reduced `mixed` `lookup_steps` from **454 → 238 (-47.6%)** with zero extra allocations.
3. **Existing cursor and native-call reductions verified in `text/emphasis.odin`**:
   * Monotone `emph_is_scalar_from` + O(1) ASCII fast path in `emph_validate` (0.25–0.46 µs).
   * Monotone `emph_stop_ceil_from` + adjacent-endpoint reuse (`r.from == prev_to`) in `emph_plan` (0.29–0.58 µs).
   * Borrowing the `CT.LineGetGlyphRuns` array from `emph_preflight` instead of querying Core Text twice (0.08–0.17 µs).
   * Skipping `CG.ContextSetAlpha` when `common_alpha` is true and skipping `CG.ContextConcatCTM` when `k == 0 && offset == 0`.
   * *Variance note on `Flags_Clear` vs `Styled`*: Across repeated runs, `Flags_Clear` shows a lower minimum latency floor on all four lines (e.g., 300-sample stability run mins: `normal` 41.0 vs 49.8 µs, `dense` 108.1 vs 119.0 µs, `japanese` 42.2 vs 43.9 µs, `mixed` 68.0 vs 71.0 µs), while medians fluctuate with macOS Core Graphics / Core Text scheduling and thermal jitter (e.g., `mixed` 300-sample median 95.3 vs 73.6 µs, and prior run `6r2kjqb1` `japanese` median 59.0 vs 44.8 µs). No unconditional median speedup of `Flags_Clear` over `Styled` is claimed.

### Rejected / Negative Experiments (Evidence-Driven Restraint)

* **Common-alpha sweep (`alpha < 1`, 168,160-byte bitmap, `.raven/opt-alpha-bench`, 200 timed iterations after 20 warmups)**:
  * Existing scalar loop (`pixels[i] = u8(f32(pixels[i]) * alpha + 0.5)`): **29.08 µs** median (p95 29.17 µs)
  * `#no_bounds_check` scalar loop: 33.75 µs median
  * `[256]u8` LUT with `u32` zero-pixel skip: 78.33 µs median (0.4× — glyph-edge branch mispredictions defeat pipelining and vectorization)
  * Manual `#simd[4]f32`: 52.79 µs median
  * Manual `#simd[16]f32`: 33.75 µs median
  * Manual `#simd[16]f32` with 16-byte zero skip: 98.04 µs median
  * *Decision*: Kept the exact original loop unchanged — LLVM already emits tighter auto-vectorized NEON code than every manual variant and guarantees bit-for-bit parity with `rasterize` and `rasterize_styled`.
* **Stack index scratch / merging per-strike `SaveGState`**: Rejected without code changes because `design.md` and `Emphasis.qnt` require allocator-owned scratch (covered by allocation-failure and replay protocols) and per-strike graphics-state isolation.

## Measured Performance and Work Counts

### Warmed Uninstrumented Timings (`check.py` run `text-emphasis-check.wxgy3iji`, 10 warmups / 100 samples, `scale = 2x2`)

Source: `.raven/text-emphasis-check.wxgy3iji/bench/timings.txt` (log `029-bench-run.log`, exit `0`).

| Line | Stops | `Ordinary` med / p95 (min) (µs) | `Styled` med / p95 (min) (µs) | `Flags_Clear` med / p95 (min) (µs) | `Emphasized` med / p95 (min) (µs) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `normal` | 71 | 37.2 / 43.2 (36.4) | 69.9 / 80.2 (49.7) | 43.8 / 44.6 (43.2) | 51.2 / 57.2 (50.2) |
| `dense` | 68 | 36.2 / 37.0 (35.7) | 124.2 / 128.3 (121.3) | 111.7 / 114.7 (108.5) | 155.0 / 255.1 (152.3) |
| `japanese` | 34 | 38.2 / 40.3 (36.8) | 60.4 / 105.6 (46.7) | 57.7 / 59.6 (56.0) | 56.6 / 72.3 (55.5) |
| `mixed` | 47 | 41.8 / 47.4 (41.0) | 74.2 / 160.2 (72.8) | 69.3 / 125.9 (68.0) | 205.0 / 589.7 (135.7) |

*Variance note*: Occasional OS scheduling / thermal tail spikes (up to 32–93 ms `max_us`) appear in Core Graphics / Core Text across `Ordinary`, `Styled`, `Flags_Clear`, and `Emphasized` on macOS. For comparison, the pre-edit 10/100 run (`text-emphasis-check.s6fn76gb`) measured `normal` 35.8 / 50.6 / 43.4 / 51.0 µs, `dense` 36.1 / 131.2 / 115.8 / 160.5 µs, `japanese` 29.8 / 44.5 / 42.3 / 55.5 µs, `mixed` 42.5 / 73.4 / 68.2 / 138.0 µs; a 30-warmup / 300-sample run on `s6fn76gb/bin/emphasis-bench` measured medians `normal` 36.0 / 57.0 / 43.1 / 66.0 µs, `dense` 42.1 / 137.7 / 127.5 / 240.9 µs, `japanese` 31.7 / 61.0 / 50.8 / 74.0 µs, `mixed` 42.0 / 73.6 / 95.3 / 217.9 µs (with stable floors `min_us` within 1–2 µs across runs).

### Instrumented Work Counts (`Emph_Probe`, `check.py` run `text-emphasis-check.wxgy3iji`)

Source: `.raven/text-emphasis-check.wxgy3iji/bench/work-counts.txt` (log `013-odin-test-debug.log`, exit `0`).

| Line | Stops | Runs | Native runs | Glyphs | Spans | Strikes | Draws | Lookup steps | Scratch bytes | Bitmaps | Bitmap bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `normal` | 71 | 71 | 1 | 71 | 6 | 8 | 8 | 213 | 0 | 1 | 169,760 |
| `dense` | 68 | 68 | 1 | 68 | 68 | 102 | 102 | 204 | 0 | 1 | 179,040 |
| `japanese` | 34 | 34 | 1 | 34 | 12 | 18 | 18 | 102 | 0 | 1 | 160,480 |
| `mixed` | 47 | 47 | 13 | 48 | 30 | 44 | 44 | 238 | 96 | 1 | 132,096 |

Every line allocates exactly 1 bitmap (`bitmaps = 1`), inspects each glyph once, issues `draws == strikes <= 2 * glyphs`, achieves the exact 3.00 lookup-step/glyph floor on sequential runs (`normal`, `dense`, `japanese`, plus the 300-glyph leading-gap fixture at 900 steps), and uses `0` scratch bytes when Core Text exposes direct index pointers (and one `96`-byte buffer for `max_glyphs = 12` on `mixed` where a native run requires copy).

## Reproduction

Run `mise run verify:text-emphasis` on macOS. Inspect the new manifest and
the log entries for the benchmark, work counts, mutation controls and native
test runs. The earlier timing sample above is historical. Its timings do
not establish performance under concurrent verification workloads.
