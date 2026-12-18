# Implementation: Batched CoreText Caret Positions

Implemented the approved batched CoreText caret position lookup API, `build_stops` integration, unit tests, external Quint production replay driver, public consumer regression suite, paired native benchmark harness, and `text/positions/check.py` verification suite. Contract files (`text/positions/design.md`, `text/positions/Positions.lean`, `text/positions/positions.qnt`) and `.raven/caret-positions-contract.json` are unchanged.

## Modified and Added Files

| Path | Role |
|---|---|
| `text/positions.odin` | Darwin-only (`#+build darwin`, `package gekko_text`) public `caret_positions`, public deterministic `Position_Collector` operations for external replay, synchronous stack-block ABI wrapper for `CT.LineEnumerateCaretOffsets`, conservative run-eligibility guard, and shared private `fill_caret_positions` routine. Zero production benchmark counters or `#config` hooks. |
| `text/line.odin` | Integrated `fill_caret_positions` into `build_stops` (via private `build_stops_with_lookup`) while preserving the empty-line path, `native_boundaries`, `caret_stop_units`, `scalar_for_unit` + `table.bytes[k]`, `.Inconsistent_Ranges`, atomic publication of `line.stops`, and exact required allocation count. `caret_boundaries` (`text/boundaries.odin`) and `text/index.odin` are untouched. |
| `text/positions_test.odin` | `#+test` unit, validation/overflow, collector edge-semantics, real CoreText differential (nonzero typesetter origins, scripts, styled/fallback runs, attachments, truncation, justification, vertical forms, non-identity matrix), OOM/zero-scratch, atomic no-premature-publication, and test-only `positions_corpus_stats` fallback-call tests. |
| `text/positions/replay/main.odin` | External Quint production replay driver using `vendor/raven/quint-odin` `Driver` + `run_suite`, dispatching `op`/`eventId`/`fault` through `position_collector_{init,push,slot,finish}` with post-finish `init` resets and full 10-field comparison under a tracking allocator. |
| `text/positions/consumer/main.odin` | External public consumer (`package main`) exercising 172 independent CoreText and integrated `line_init` cases against direct `CT.LineGetOffsetForStringIndex` calls and independent UTF-8 prefix walks, plus validation, OOM, borrowed retain-count, and poisoned-stream checks (`POSITIONS_EQUIVALENT cases=172 leaks=0 bad_frees=0`). |
| `text/positions/bench/main.odin` | Paired alternating `-o:speed` native benchmark comparing direct scalar lookup against `caret_positions` on identical pre-shaped `CTLine` instances at 32, 256, 1024, and 4096 UTF-16 units for ASCII, Japanese, and mixed-direction corpora, with external tracking-allocator scratch measurement. |
| `text/positions/check.py` | End-to-end verification driver taking a private output directory (creating a fresh `check.*` subdirectory inside it), checking tools/contract/imports, Quint named tests + replay negative controls, consumer in `-o:none` and `-o:speed`, test-only corpus fallback stats + paired speed benchmarks, and isolated baseline/mutant/restored controls for `wrong_index`, `lost_secondary`, and `premature_publication`, emitting `CARET_POSITIONS_OK` once. |

## Key Design and ABI Implementation Details

1. **Public API and ownership (`text/positions.odin`)**:
   - `caret_positions :: proc(line: CT.LineRef, units: []int, allocator := context.allocator) -> ([]Stop, Error)` borrows `line` and `units` without retaining or releasing `line`.
   - Reads `CT.LineGetStringRange(line)` once. Validates `line != nil` (`.Bad_Input`), nonnegative range components (`.Inconsistent_Ranges`), signed representability and `n <= maxIndex - b` (`.Too_Large`), `len(units) <= max(int) / size_of(Stop)` (`.Too_Large`), and strictly increasing line-local `units` in `[0, span]` (`.Bad_Input`) before any allocation.
   - Empty `units` on a valid line returns `nil, .None`. Real zero-length `CTLine` uses direct lookup at `[0]`.
   - On success returns an exact-length `[]Stop` with `byte_offset = 0` (joinable by ordinal) and local `utf16_offset`; on any error frees owned storage and returns `nil`.

2. **Zero-scratch staging in unpublished `[]Stop`**:
   - During collection, `Position_Collector` stages the two 2-bit per-side hit states (`0 = Absent`, `1 = Single`, `2 = Duplicate`) in `stops[i].byte_offset` and the first leading/trailing coordinates in `stops[i].primary` / `stops[i].secondary`.
   - `position_collector_finish` overwrites every field of `stops[i]` before returning `.None`, and `build_stops` assigns `line.stops = stops` only after final success.
   - Confirmed `scratch_allocs == 0` across all 12 benchmark configurations and exact 1-allocation success under `positions_allocation_budget_and_oom`.

3. **Synchronous C Block ABI (`CT.LineEnumerateCaretOffsets`)**:
   - Uses a stack-allocated `Caret_Block` literal matching `core:sys/darwin/Foundation/Foundation_extras_block.odin` (`_NSConcreteStackBlock`, `flags = 0`, `reserved = 0`, `proc "c"` invoke taking `^Caret_Block` + `c.double, CF.Index, c.bool, ^c.bool`, descriptor `{0, size_of(Caret_Block)}`, captured `^Position_Collector`), cast to `CT.LineEnumerateCaretOffsets`'s block parameter type.
   - `caret_block_invoke` calls a `"contextless"` helper (`position_collector_push_raw`) with an IEEE-754 bit-mask finite check (`(bits & 0x7FF0_0000_0000_0000) != 0x7FF0_0000_0000_0000`), avoiding any Odin `context` dependency, allocation, panic, or nested CoreText query inside the callback. `stop` is left `false`.
   - Out-of-range parent indices or nonfinite offsets set `collector.poisoned = true` and ignore that event while preserving subsequent valid slot updates (matching `positions.qnt` replay semantics) and forcing full scalar fallback during finish.
   - Acceptance requires `!poisoned`, strictly interior `0 < u < span`, both sides `Single`, and exact `u64` bit equality (`transmute(u64)st.primary == transmute(u64)st.secondary`), preserving signed zeros and never merging via the `1e-6` `has_secondary` threshold.

4. **Conservative run eligibility (`line_eligible_for_enumeration`)**:
   - Inspects borrowed `CT.LineGetGlyphRuns(line)` with zero allocations.
   - Falls back to direct lookup if runs are missing/empty, any run has negative or non-positive range, any run range escapes `[base, base+span)`, cumulative run lengths do not equal `span`, `RunStatusFlag.HasNonIdentityMatrix` is set, `CT.kGlyphInfoAttributeName` is present, or `CT.kVerticalFormsAttributeName` is active/non-boolean.
   - Empirically verified exact bit-for-bit equality against direct `CT.LineGetOffsetForStringIndex` across ASCII, CJK, Hebrew, Arabic, mixed bidi + digits, emoji ZWJ/flags/modifiers/keycaps, supplementary scalars, combining marks, ligatures, tabs, hard breaks in typesetter lines, trailing spaces, styled multi-font runs, `CTRunDelegate` attachments, truncated lines (`.Start`/`.Middle`/`.End` with single- and multi-unit tokens), justified lines, vertical forms, and non-identity text matrices.

5. **Package boundary and imports**:
   - Retained existing `package gekko_text` boundary (`text/positions.odin` adds only `base:intrinsics`, `core:c`, and Darwin `libSystem`'s `_NSConcreteStackBlock` alongside existing `CF`/`CG`/`CT` imports).
   - No new framework, GPU handle, renderer, or package dependency was introduced. `mise run verify:packages` passed across all 201 production files and `tests/imports`.

## Crossover Threshold and Paired Native Measurements

Host: Apple M4 (32 GiB RAM), macOS 26.5.2 (`25F84`), Odin `dev-2026-12-nightly:709b1cf`, `-o:speed`, `--pairs 11 --warmup 2`, pre-shaped `CTLine`s (shaping excluded; both direct and batched allocate/populate/checksum/free an identical `[]Stop`). Evidence saved at `.raven/caret-positions-check.HmfPVIg3/check.o4eeud3r/bench/report.json` and `.raven/caret-positions-check.HmfPVIg3/check.o4eeud3r/report.json`.

| Corpus | Units | Stops | Fallback calls | Scratch allocs | Direct median (µs) | Direct p95 (µs) | Batch median (µs) | Batch p95 (µs) | Speedup (median) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `ascii` | 32 | 33 | 2 | 0 | 10.122 | 12.893 | 1.684 | 2.244 | 6.012× |
| `ascii` | 256 | 257 | 2 | 0 | 534.591 | 5861.648 | 12.013 | 14.544 | 44.501× |
| `ascii` | 1024 | 1025 | 2 | 0 | 27795.750 | 39737.969 | 48.094 | 99.135 | 577.949× |
| `ascii` | 4096 | 4097 | 2 | 0 | 436287.500 | 750692.250 | 186.208 | 265.541 | 2343.012× |
| `japanese` | 32 | 33 | 2 | 0 | 10.055 | 1073.889 | 1.939 | 2.138 | 5.186× |
| `japanese` | 256 | 257 | 2 | 0 | 366.615 | 12245.490 | 12.133 | 17.081 | 30.217× |
| `japanese` | 1024 | 1025 | 2 | 0 | 35991.000 | 75586.271 | 48.438 | 73.302 | 743.040× |
| `japanese` | 4096 | 4097 | 2 | 0 | 553860.792 | 801225.167 | 190.833 | 310.209 | 2902.332× |
| `mixed_bidi` | 32 | 33 | 7 | 0 | 10.332 | 10.458 | 3.077 | 1458.716 | 3.357× |
| `mixed_bidi` | 256 | 257 | 42 | 0 | 421.487 | 7119.742 | 27.331 | 39.065 | 15.422× |
| `mixed_bidi` | 1024 | 1025 | 167 | 0 | 36398.709 | 60281.094 | 196.375 | 418.208 | 185.353× |
| `mixed_bidi` | 4096 | 4097 | 662 | 0 | 516336.000 | 655921.750 | 6673.750 | 126603.917 | 77.368× |

Notes on measurements:
- `CARET_ENUM_MIN_REQUESTS :: 32` is already well past the crossover point: at 32 units (33 stops) batched lookup is 3.36×–6.01× faster by median across all three corpora, scaling to 2,343× (`ascii`) and 2,902× (`japanese`) at 4096 units where direct `CTLineGetOffsetForStringIndex` exhibits quadratic cost in CoreText.
- Adverse/tail observation: on `mixed_bidi` at 32 units, one outlier sample produced a `batch_p95_us` spike of 1458.716 µs (vs 3.077 µs median and 10.458 µs direct p95), consistent with OS scheduling preemption on a single 64-iteration batch; on `mixed_bidi` at 4096 units, 662 bidi directional transitions require scalar fallback (`6.67 ms` median vs `516.3 ms` direct, 77.4× faster). These measurements cover caret position lookup only and make no claims about whole-frame performance.

## Verification Results

All checks passed with exit code `0` on the final tree (contract SHA-256 unchanged):

- `RAVEN_RUNNER=text/positions/replay .raven/raven quint test text/positions/positions.qnt safe 100 60 12345`: exit `0`, `Replayed 100 traces`, 0 leaks / 0 bad frees (traces under `.raven/traces.3267701238`).
- `mise exec -- python -B text/positions/check.py .raven/caret-positions-check.HmfPVIg3`: exit `0`, `CARET_POSITIONS_OK` (report at `.raven/caret-positions-check.HmfPVIg3/check.o4eeud3r/report.json`):
  - `quint test text/positions/positions.qnt`: 3/3 named tests (`reverseTest`, `duplicateTest`, `conflictTest`) passed.
  - Replay negative controls: corrupted `calls` (step 1), `output` (step 4), and `slots` (step 3) each rejected with exit `1` and exact field diagnostics.
  - Public consumer `-o:none` and `-o:speed`: `POSITIONS_EQUIVALENT cases=172 leaks=0 bad_frees=0`.
  - Isolated mutation controls (clean `-vet` compile, targeted runtime failure, passing baseline and restoration):
    - `wrong_index`: exit `1`, `SECONDARY_MISMATCH case=ts_dense_53_24 idx=1 u=1 parent=54 ...`.
    - `lost_secondary`: exit `1`, `LOST_SECONDARY integrated case=integrated_tiny_bidi idx=1 u=1 ...`.
    - `premature_publication`: exit `1`, `PREMATURE_PUBLICATION` (zero memory/bad-free errors).
- `mise run verify:packages`: exit `0` (`Darwin imports checked in 201 production files`, all `deps.py` closures, `odin test tests/imports -vet`).
- `mise run test:text`: exit `0` (`Finished 136 tests in 4.358406s. All tests were successful.`, plus all 6 Lean proofs `Index`, `Composite`, `Placement`, `Prepared`, `Interleave`, `Styled`).
- `odin test text -o:none -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/positions-unit-none`: exit `0`, `Finished 136 tests in 45.194454s. All tests were successful.`
- `odin test text -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/positions-unit-speed`: exit `0`, `Finished 136 tests in 8.774137s. All tests were successful.`
- `odin run text/boundaries/consumer -vet -o:speed -out:.raven/positions-orig-boundaries`: exit `0`, `CARET_EQUIVALENT cases=175 leaks=0 bad_frees=0`.
