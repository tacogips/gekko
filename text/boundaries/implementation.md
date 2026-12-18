# Implementation: Native caret boundaries without shaping

## Public API and package boundary

Added `caret_boundaries` to `package gekko_text` in `text/boundaries.odin` (tagged `#+build darwin`):

```odin
caret_boundaries :: proc(
    text: string,
    allocator := context.allocator,
) -> (
    units: []int,
    err: Error,
)
```

- **Direct imports**: `text/boundaries.odin` imports only `CF "core:sys/darwin/CoreFoundation"`. No Core Text, Core Graphics, Metal, font, GPU, or application dependency is introduced on this path.
- **Unchanged existing implementation**: `text/line.odin`, `text/index.odin`, `line_init`, `build_stops`, `line_stops`, and all renderers remain untouched as independent regression oracles. `text/boundaries/design.md`, `text/boundaries/Caret.lean`, and `text/boundaries/boundary.qnt` remain byte-identical to `.raven/caret-boundaries-contract.json`.
- **Pipeline and failure cleanup**:
  1. `index_table_init(&table, text, allocator)` runs `validate_line_text` first (`MAX_TEXT_BYTES = 1 << 24` inclusive, `.Too_Large` before decoding, `.Invalid_UTF8`, all seven hard breaks as `.Hard_Break`, embedded NUL and encoded U+FFFD accepted) and builds prefix tables; `defer index_table_destroy(&table)` releases them on every exit path.
  2. `cf_string_from_utf8(text)` creates a `CFString` using the explicit byte length, returning `.Native` on `nil`, with `defer release(rawptr(cf))`, and verifies `int(CF.StringGetLength(cf)) == total16` or returns `.Inconsistent_Ranges`.
  3. `native_boundaries(cf, total16, allocator)` enumerates contiguous positive composed-character ranges (emitting `[0]` with zero range queries when `total16 == 0`); `defer delete(native, allocator)` frees the slice on exit.
  4. `caret_stop_units(text, &table, native, allocator)` verifies endpoints, strict monotonicity, and scalar alignment, applies the glue mask, and returns the caller-owned `[]int` slice (or `nil, err`).
- **Ownership**: On success, all temporary allocations and the `CFStringRef` are released before returning the single caller-owned `[]int` (so tracked live blocks equal 1). On failure, `nil` is returned with 0 retained allocations or Core Foundation references.
- **Package closure**: Verified with `mise run verify:packages` (exit 0): `darwin_imports.py` checked 190 production files, `text` production closure remains `["metal", "text"]`, and `odin test tests/imports -vet` passed.

## Components added

| Path | Role |
| --- | --- |
| `text/boundaries.odin` | Public `caret_boundaries` procedure in `package gekko_text`. |
| `text/boundaries/replay/main.odin` | Production Quint replay driver for `boundary.qnt` (`RAVEN_RUNNER=text/boundaries/replay`). Dispatches only `op`, `arg`, and `failAlloc`; allocates the 9 fixtures outside the SUT tracking allocator; injects `.Out_Of_Memory` on `failAlloc`; derives `live` from `len(s.track.allocation_map)`; rejects bad frees immediately; compares all 10 model fields including the full `units` list; cleans up owned results even on divergence; prints `Replayed N traces`. |
| `text/boundaries/lean_diff/main.odin` | Runs real `index_table_init` + `caret_stop_units` on the 5 `Gekko.Text.Caret.vectors` inputs (including synthetic `[0,2,3]` omission for `"abc"`) and independently runs public `caret_boundaries` with real Core Foundation segmentation, verifying 0 leaks and 0 bad frees. |
| `text/boundaries/bench/main.odin` | Optimized (`-o:speed`) single-binary paired benchmark comparing `line_init` + `line_stops` + `line_destroy` against `caret_boundaries` + `delete` with preflight offset equality, separate warmups, alternating order, checksummed consumption of every UTF-16 offset, and raw/median/nearest-rank p95/ratio reporting. |
| `text/boundaries/check.py` | Independent verification runner taking a fresh evidence directory and running all gates below before printing `CARET_BOUNDARIES_OK`. Keeps repository inputs unmodified and uses a private temporary run directory under `scripts/odin_paths.py`. |

## Resolution of design-review notes

1. **Mutation isolation**: `check.py` copies `metal/` and `text/` into `<evidence>/mut/workspace/` and mutates only the copied `boundaries.odin`, leaving the repository untouched even on failure.
2. **Executable Core Text / per-stop symbol guard**: `check.py` combines static transitive call-graph inspection across non-test `text/*.odin` (14 reachable procedures, zero `CT.*`, `CG.*`, `MTL.*`, shaping, font, or per-stop calls) with a standalone `-o:speed -extra-linker-flags:-dead_strip` probe calling only `caret_boundaries`. `nm -u` confirms zero Core Text / Core Graphics / Metal symbols in the probe, while a positive control on the `bench` binary confirms `_CTLineGetOffsetForStringIndex` and `_CTLineCreateWithAttributedString` are detected when present. `otool -L` confirms only system libraries are linked.
3. **Fresh Lean differential without modifying `Caret.lean`**: `check.py` builds oleans into `<evidence>/lean/olean` via `RAVEN_LEAN_OLEAN=<evidence>/lean/olean .raven/raven lean olean text/boundaries/Caret.lean` and evaluates `Gekko.Text.Caret.vectors` from `<evidence>/lean/eval_vectors.lean` with `LEAN_PATH=<evidence>/lean/olean`.
4. **Build tag and package closure**: `text/boundaries.odin` uses `#+build darwin`, removes unused imports to pass `-vet`, and passes `mise run verify:packages`.

## Verification results

Environment (single machine, macOS):
- OS: `macOS 26.5.2 (25F84)`
- Hardware: `Apple M4`, `32 GiB` (`34359738368` bytes)
- Toolchain: `odin dev-2026-12-nightly:709b1cf`, `Lean 4.36.0`, `quint 0.35.0`

Commands executed:
- `mise run test:text` -> exit `0` (`Finished 120 tests in 4.489115s. All tests were successful.` plus all 6 existing Lean proofs).
- `mise run verify:packages` -> exit `0` (`Darwin imports checked in 190 production files`, `text` closure clean, `tests/imports` passed).
- `RAVEN_RUNNER=text/boundaries/replay .raven/raven quint test text/boundaries/boundary.qnt safe 100 60 12345` -> exit `0` (`Replayed 100 traces`, trace directory `.raven/traces.7729785941`).
- `mise exec -- python -B text/boundaries/check.py .raven/caret-boundaries-impl.6AGXDg3s` -> exit `0` (`CARET_BOUNDARIES_OK`, full report at `.raven/caret-boundaries-impl.6AGXDg3s/summary.json`):
  - **Lean differential** (`.raven/caret-boundaries-impl.6AGXDg3s/logs/006-lean-olean.log` .. `009-lean-diff-run.log`): 5/5 rows and lengths matched between Lean `Gekko.Text.Caret.vectors` and Odin `index_table_init` + `caret_stop_units`: `[0]`, `[0,1,3,4]`, `[0,2,3]`, `[0,4,8]`, `[0,2,3]`. Public `caret_boundaries` matched rows 0–3 and produced `[0,1,2,3]` on `"abc"` (distinguishing synthetic native omission from real Core Foundation segmentation), with `leaks=0 bad_frees=0`.
  - **Replay negative control** (`.raven/caret-boundaries-impl.6AGXDg3s/logs/012-replay-ctrl-baseline.log` .. `014-replay-ctrl-corrupt-calls.log`): unmodified `0.itf.json` passed (`Replayed 1 traces`); corrupting `units` and `calls` at step 12 each exited `1` (zero memory errors) naming `step 12` and `field units:` / `field calls:`.
  - **Isolated semantic mutation** (`.raven/caret-boundaries-impl.6AGXDg3s/logs/015-mut-original-build.log` .. `020-mut-restored-run.log`): original passed (`MUTATION_HARNESS_OK`), drop-final-unit mutant compiled cleanly and failed with exit `1` and `MISMATCH_LEN case=abc got=3 want=4`, restored passed (`MUTATION_HARNESS_OK`).
  - **No-shaping guard** (`.raven/caret-boundaries-impl.6AGXDg3s/logs/023-probe-build.log` .. `027-probe-otool.log`): 14 reachable procs in `text/*.odin` (`caret_boundaries`, `index_table_init`, `index_table_destroy`, `cf_string_from_utf8`, `release`, `native_boundaries`, `caret_stop_units`, `validate_line_text`, `glue_allowed`, `scalar_for_unit`, `is_hard_break`, `is_extend`, `is_regional_indicator`, `rank_in`); `probe` executed (`PROBE_OK count=10 last=17`) with 0 forbidden Core Text / Core Graphics / Metal symbols; positive control confirmed `_CTLineGetOffsetForStringIndex` and `_CTLineCreateWithAttributedString` in `bench`.

## Paired native benchmark results

Single `-o:speed` binary (`.raven/caret-boundaries-impl.6AGXDg3s/bin/bench`), fixed uniform baseline (`family=system_ui`, `size_pt=16.0`), preflight offset equality verified for every corpus, separate warmups (`warmup=3` batches), `15` alternating pairs (`base_first` on even pairs, `new_first` on odd pairs), identical batch size within each pair, timing creation + all allocations + checksummed consumption of every UTF-16 offset + destruction. Raw log: `.raven/caret-boundaries-impl.6AGXDg3s/bench/results.txt`.

| Corpus | Bytes | UTF-16 | Stops | Pairs | Batch | Baseline median (us) | Baseline p95 (us) | New median (us) | New p95 (us) | Baseline / New median | Checksum |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `ascii_4096` | 4096 | 4096 | 4097 | 15 | 4 | 735,629.938 | 908,763.646 | 1,262.927 | 26,720.708 | 582.48x | `0x0849f043fbe67fc0` |
| `long_japanese` | 3456 | 1152 | 1033 | 15 | 4 | 63,660.094 | 119,341.458 | 284.792 | 24,523.792 | 223.53x | `0x615c94ed43e9fdc0` |
| `mixed_grapheme` | 1776 | 1104 | 769 | 15 | 8 | 74,216.864 | 125,707.891 | 303.891 | 2,389.500 | 244.22x | `0xc2560747e7daa780` |

Raw per-call timings (microseconds, `(order: base_us / new_us)`):
- `ascii_4096`:
  - p0 `base_first`: 735629.938 / 1262.927; p1 `new_first`: 761350.083 / 567.115; p2 `base_first`: 830394.323 / 406.115; p3 `new_first`: 762181.823 / 13583.729; p4 `base_first`: 908763.646 / 26720.708
  - p5 `new_first`: 777397.906 / 11387.427; p6 `base_first`: 625206.896 / 414.542; p7 `new_first`: 658036.906 / 8033.792; p8 `base_first`: 648458.396 / 521.208; p9 `new_first`: 746212.052 / 600.854
  - p10 `base_first`: 685811.479 / 4152.386; p11 `new_first`: 521150.156 / 448.198; p12 `base_first`: 641387.927 / 1336.208; p13 `new_first`: 632800.604 / 406.969; p14 `base_first`: 783287.802 / 1371.635
- `long_japanese`:
  - p0 `base_first`: 64189.073 / 282.115; p1 `new_first`: 63840.021 / 24523.792; p2 `base_first`: 11320.511 / 343.323; p3 `new_first`: 67841.906 / 351.844; p4 `base_first`: 66125.281 / 380.510
  - p5 `new_first`: 55847.552 / 278.083; p6 `base_first`: 56967.000 / 282.604; p7 `new_first`: 66697.323 / 275.906; p8 `base_first`: 63660.094 / 16373.677; p9 `new_first`: 38536.261 / 328.990
  - p10 `base_first`: 35192.667 / 585.500; p11 `new_first`: 119341.458 / 284.792; p12 `base_first`: 50733.166 / 272.948; p13 `new_first`: 72549.417 / 267.573; p14 `base_first`: 41120.948 / 280.281
- `mixed_grapheme`:
  - p0 `base_first`: 58773.995 / 225.734; p1 `new_first`: 45255.938 / 222.266; p2 `base_first`: 74216.864 / 303.891; p3 `new_first`: 63871.240 / 226.661; p4 `base_first`: 85564.213 / 1038.104
  - p5 `new_first`: 125707.891 / 1227.432; p6 `base_first`: 90702.562 / 261.729; p7 `new_first`: 125449.698 / 214.698; p8 `base_first`: 94700.802 / 2389.500; p9 `new_first`: 67430.047 / 504.458
  - p10 `base_first`: 70355.943 / 325.281; p11 `new_first`: 92785.969 / 488.849; p12 `base_first`: 73939.614 / 354.714; p13 `new_first`: 104630.088 / 243.521; p14 `base_first`: 71253.505 / 222.792

Both required corpora (`ascii_4096` and `long_japanese`) as well as `mixed_grapheme` show strictly lower medians for `caret_boundaries` than the uniform-line baseline.

## Remaining cost and scope

- Within `caret_boundaries`, callers still pay for strict UTF-8 validation, UTF-8/UTF-16 prefix tables (`index_table_init`), `CFString` construction, `CFStringGetRangeOfComposedCharactersAtIndex` iteration, glue-mask calculation, and binary searches (`scalar_for_unit`).
- **Remaining cost outside this API**: The measured speedups (223x–582x) apply **only** to caret-boundary enumeration before row styling. The separate styled layout pass (for example in Emaki after `native_segment_begin`) still creates fonts, shapes styled `CTLine` rows, computes typographic metrics, and queries visual caret/glyph geometry separately; this API does not eliminate or accelerate that downstream shaping pass.
