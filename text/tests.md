# Text package tests

Run the portable validation and index tests with `mise run test:text-index`.


On macOS, `odin test text -vet -out:.raven/text-fixed` passed all 55 tests
with allocation tracking. The GPU checks require a Metal device. Clipping
uses splits through the measured ink box so both retained and excluded
regions contain visible glyph pixels. The GPU tests cover this machine's
fonts and device.

Run `mise run test:text` to include the Lean audit. The index proof covers
scalar offsets. It does not certify font shaping or GPU output.

## Test inventory

### Existing, from the implementation step

- `index_test.odin` (CPU): linear-scan comparison from -2 to two past the end, `max(int)`/`min(int)`, known `a😀b` and `𠮷野 Lean` values, strictly increasing tables, validation and hard breaks, glue rules, fail-closed native ranges.
- `layout_test.odin` (Core Text, raster): metrics, trailing spaces, empty text, family substitution, input validation, safe stops, hit-test sweeps, bidi, premultiplication, padding, baseline orientation, color emoji, zero opacity, tracking and failing allocators.
- `gpu_test.odin` (Metal): offscreen readback comparing ink, background, partial alpha, clipping and (3,2)-point positioning against a CPU source-over model.

### Added in this step: `contract_test.odin`

| Group | Tests | What they check |
| --- | --- | --- |
| Contract (ported from Rust) | `contract_range_endpoints_convert_independently`, `contract_pdfkit_utf16_ranges`, `contract_bukko_and_emaki_placement` | `input.rs` clamping and round-down, with bytes 1..5 ↔ units 1..3 in `a😀b` and independent range endpoints. PDFKit `𠮷野 Lean` L at unit 4 and byte 8. Bukko 1.25× label height, baseline and centered pen. Emaki pen subtraction. `scale_for_target` for 1×, 2×, non-uniform, zero, negative, NaN and infinity. |
| Boundary | `boundary_utf8_acceptance_edges`, `boundary_hard_breaks_everywhere`, `boundary_text_length_limit`, `boundary_single_scalar_width_classes`, `boundary_empty_and_destroyed_tables_are_total`, `boundary_rank_function`, `boundary_glue_runs_and_edges`, `boundary_line_rejects_bad_input_without_residue` | Every UTF-8 width edge (U+007F, 0080, 07FF, 0800, D7FF, E000, FFFF, 10000, 10FFFF), surrogates, overlongs, truncations and bad leads. All seven hard breaks at the start, middle and end, and the near misses U+0084, U+0086, U+2027 and U+202A. The `MAX_TEXT_BYTES` limit (+1 is `Too_Large`, exact is accepted). Every interior byte of each width class. Zero, empty and twice-destroyed tables. `rank_in` at both ends. Regional-indicator pairing, ZWJ, stacked marks and leading extenders. Bad font sizes, bad family and hard breaks leave a zero `Line`, and queries on one return `Not_Ready`. |
| Differential (CPU) | `differential_random_tables_vs_linear_scan`, `differential_glue_vs_backward_reference`, `differential_glue_never_splits_surrogates` | 400 seeded random strings over a 31-scalar pool. Both searches against a linear scan at every offset from -2 to +2. The Lean projection laws: `G(F(b))` equals the floor byte, and `F(G(u))` is within one unit and idempotent. Monotonicity. `caret_stop_units` on random native subsets against a reference that counts the regional-indicator run backwards (the package counts forwards). Every stop is a scalar start with an exact round trip. |
| Differential (Core Text) | `differential_line_stops_vs_references`, `differential_line_conversions_vs_references` | For 11 samples, including bidi, ZWJ, flags and ligatures: stops are reference stops with matching UTF-16 offsets and increasing bytes. `caret_at` equals the greatest stop at or below the clamped byte. Every `hit_test` over a half-point sweep lands on a reference stop. `Line` conversions match the linear scan. |
| Allocation | `failing_allocator_unwinds_tables_and_stops`, `repeated_table_teardown_leaves_no_allocations` | Failing the nth allocation for n in 0..<16 returns `.Allocation` with zero residue and no leak. 50 build/destroy cycles under a tracking allocator leave an empty map. |

### Added in the corrective pass: `review_test.odin`

The malformed-bearing test exposed an overflow for the minimum signed integer. The validator now compares both bounds directly. All seven regression tests pass.

| Test | Finding | What it checks |
| --- | --- | --- |
| `review_safe_hint_ignores_unsafe_offsets` | 1 | `safe_hint` accepts only exact stop offsets; interior (inside a surrogate pair), negative, `min`/`max` and out-of-range hints give -1 instead of flooring. |
| `review_hit_test_never_returns_unsafe_stop` | 1 | `hit_test` at, and half a point either side of, every primary and secondary stop position over surrogate, combining, ZWJ, bidi and CJK text returns a listed stop. |
| `review_bitmap_validate_rejects_malformed` | 2 | Negative width or height, oversize dimensions, short stride, zero stride, short pixels, `stride * height` overflow, bad scale (0, negative, inf, NaN), far offsets, zero record; empty bitmaps with a valid scale pass. Pure CPU. |
| `review_upload_rejects_before_driver` | 2 | Each malformed bitmap returns an error before any driver call, leaves a zero sprite (also from a dirty one), `sprite_destroy` is safe afterwards, and a valid upload still works. |
| `review_nil_guards` | 3 | Constructors return `Bad_Input`, queries `Bad_Input`/zero, destroyers no-op on nil. |
| `review_painter_failed_init_owns_nothing` | 3 | A failed `painter_init` leaves a zero record, retries clear stale state, nothing is heap allocated (tracking allocator), and `painter_detail` never slices out of range. |
| `review_encode_rejects_invalid_use` | 3 | Nil `cmd`/`target`, wrong pixel format, missing render-target usage, bad logical size, unready/stale-scale/NaN draws and a destroyed painter are all rejected, with nothing encoded. |

Reference models in the file are independent of the package: a linear scalar walk for conversions, and a backward-looking regional-indicator rule. `is_extend` and `is_regional_indicator` are reused as data tables, so a wrong table entry would not be caught by the differential tests. The fixed samples in `index_test.odin` guard those entries.
