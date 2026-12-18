# Review: Native caret boundaries without shaping

**Verdict: Approved (`approved: true`)**

Independently inspected the full git state, all untracked files, unchanged production sources (`text/line.odin`, `text/index.odin`), the fresh verification log (`.raven/caret-boundaries-verify.log`), all 45 step logs and raw results under `.raven/caret-boundaries.j360undx/`, the 100 replayed Quint traces under `.raven/traces.7206419453/`, and the implementation evidence referenced in `implementation.md` (`.raven/caret-boundaries-impl.6AGXDg3s/`).

## Audit summary

### 1. Diff, scope, and contract integrity
- **Allowed paths only**: `git diff --name-status HEAD` is empty; untracked files are confined to `text/boundaries.odin`, `text/boundaries_test.odin`, and `text/boundaries/{check.py,implementation.md,tests.md,bench/main.odin,consumer/main.odin,lean_diff/main.odin,replay/main.odin}`.
- **Oracles preserved**: `text/line.odin`, `text/index.odin`, existing text tests, renderers, build files, and existing checks are untouched.
- **Contract stamp intact**: SHA-256 digests of `text/boundaries/design.md`, `text/boundaries/Caret.lean`, and `text/boundaries/boundary.qnt` match `.raven/caret-boundaries-contract.json` and `summary.json` identically.
- **Package boundaries**: Independently ran `darwin_imports.py` (191 production files ok), `deps.py` (`text` production closure remains `["metal", "text"]`), and `odin test tests/imports -vet` (1 test passed, 0 leaks, 0 warnings).

### 2. Direct equivalence to `line_stops`
- **Pipeline correspondence**: `caret_boundaries` in `text/boundaries.odin` calls the exact private/package helpers used by `line_init` + `build_stops`: `index_table_init` (which runs `validate_line_text` first) -> `cf_string_from_utf8` + `CF.StringGetLength == total16` check -> `native_boundaries` -> `caret_stop_units`. Empty input yields `[0]`, matching `build_stops`'s single zero `Stop`.
- **Lean proof and differential check**: Fresh `.raven/raven lean prove text/boundaries/Caret.lean` passed (`30 declarations, 22 theorems`, standard axioms only). `check.py` built fresh oleans in the evidence directory, evaluated `Gekko.Text.Caret.vectors` via `lean --run`, and confirmed 5/5 row and length equality against real `index_table_init` + `caret_stop_units` in `text/boundaries/lean_diff/main.odin` while independently confirming public `caret_boundaries` returns `[0,1,2,3]` on `"abc"` (distinguishing synthetic native omission `[0,2,3]` from real Core Foundation segmentation) with `MEM leaks=0 bad_frees=0`.
- **Consumer and in-package equivalence**: Both `odin test text` (126 tests in `-o:none` and `-o:speed` with `ODIN_TEST_THREADS=1` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`) and standalone `text/boundaries/consumer` (debug and `-o:speed`) passed with `CARET_EQUIVALENT cases=175 leaks=0 bad_frees=0` (36 named cases + `long_growth` + 138 generated combinations). Two generated inputs containing a combining mark after a regional-indicator pair (minimal case `"🇯🇵\u0301"`) fail closed in the unchanged `line_init` oracle itself with `.Inconsistent_Ranges`; both suites assert identical `.Inconsistent_Ranges` + `nil` + zero leaks and count them separately (`BOTH_FAIL cases=2`) rather than skipping them or inflating the equivalence count.

### 3. Absence of shaping, font lookup, and per-stop position queries
- **Direct imports**: `text/boundaries.odin` imports only `CF "core:sys/darwin/CoreFoundation"`.
- **Transitive call graph**: Static inspection in `check.py` (verified manually against `text/boundaries.odin`, `text/line.odin`, and `text/index.odin`) confirms the full transitive closure of `caret_boundaries` is 14 procedures with zero references to `CT.*`, `CG.*`, `MTL.*`, font creation, `CTLine` shaping, or `CTLineGetOffsetForStringIndex`.
- **Executable symbol guard**: The standalone `-o:speed -extra-linker-flags:-dead_strip` probe (`logs/041-probe-build.log` .. `045-probe-otool.log`) executed (`PROBE_OK count=10 last=17`), referenced only four Core Foundation symbols (`_CFRelease`, `_CFStringCreateWithBytes`, `_CFStringGetLength`, `_CFStringGetRangeOfComposedCharactersAtIndex`) and zero Core Text / Core Graphics / Metal symbols under `nm -u`, and linked only system libraries under `otool -L`. The positive control on `bench` confirmed `nm -u` detects `_CTLineGetOffsetForStringIndex` and `_CTLineCreateWithAttributedString` when present.

### 4. Success/failure fixtures, resource lifetime, and negative controls
- **Fixture coverage**: Covers 8 invalid UTF-8 forms, embedded NUL and NUL-only, encoded U+FFFD, all 7 hard breaks (LF, VT, FF, CR, NEL, LS, PS, at-end, CRLF), byte limits (`MAX_TEXT_BYTES` accepted at `validate_line_text`, `MAX_TEXT_BYTES + 1` rejected end-to-end as `.Too_Large`), malformed native ranges (10 cases + nil table), Japanese kana combining dakuten/handakuten, emoji modifiers, ZWJ/ZWNJ, variation selectors, keycap, flag pairs and odd regional-indicator runs, RTL Hebrew/Arabic, mixed scripts, ligatures, Hangul Jamo, Thai, Devanagari, and empty lines.
- **Resource lifetime and fault sweeps**: LIFO `defer` cleanup releases `table`, `cf`, and `native` on every exit path, leaving 1 live caller-owned slice on success and 0 allocations / 0 CF objects on failure. The allocator-failure sweep on 48x `"a😀e\u0301🇯🇵"` exercises all 11 allocation and dynamic-array resize sites (`limit = 0..10` -> `.Allocation`, `nil`, 0 leaks, 0 bad frees; `limit = 11` -> exact oracle match; `SWEEP_OK attempts=12`). Ownership tests verify input mutation/freeing after return, independent concurrent results, mutation isolation, deletion order, and reuse.
- **Quint replay and negative controls**: `.raven/raven quint test text/boundaries/boundary.qnt safe 100 60 12345` replayed 100 traces (independently verified: 100 ITF files, 61 states each, covering all ops `init`/`load`/`read`/`clear`, all fixtures `0..8`, and both `failAlloc` values) using real `caret_boundaries` calls with tracked live-block comparison. Replay negative controls passed on unmodified `0.itf.json` and failed cleanly (exit 1, zero memory errors) at step 12 on corrupted `units` and corrupted `calls`.
- **Isolated mutation controls**: All four isolated-copy mutations (drop-final-unit harness mutant, plus `value_plus_one`, `hard_break_dropped`, and `leaked_copy` consumer mutants) passed original, failed with their exact intended exit codes (`1`, `1`, `1`, `3`) and diagnostics without emitting `CARET_EQUIVALENT`, and passed after byte-verified restoration.

### 5. Paired speed measurements and interpretation
Independently recomputed all summary statistics from `.raven/caret-boundaries.j360undx/bench/results.txt` (single `-o:speed` binary, fixed `system_ui` 16.0pt baseline, preflight offset equality + leak check, 3 separate warmups per path, 15 alternating `base_first`/`new_first` pairs per corpus, identical batch size within each pair, creation + allocation + FNV-1a consumption of every UTF-16 offset + destruction inside both timed loops):

| Corpus | Bytes / UTF-16 / Stops | Pairs x Batch | Base median (us) | Base p95 (us) | New median (us) | New p95 (us) | Median ratio |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| `ascii_4096` | 4096 / 4096 / 4097 | 15 x 4 | 664,850.198 | 717,531.552 | 551.823 | 28,899.604 | 1204.83x |
| `long_japanese` | 3456 / 1152 / 1033 | 15 x 4 | 59,915.562 | 123,196.604 | 316.844 | 8,910.271 | 189.10x |
| `mixed_grapheme` | 1776 / 1104 / 769 | 15 x 8 | 63,762.771 | 85,519.792 | 266.276 | 2,675.443 | 239.46x |

- Both required corpora (`ascii_4096`, `long_japanese`) and `mixed_grapheme` show strictly lower medians (and lower p95s despite occasional multi-millisecond OS/CF scheduling spikes in 1–3 pairs).
- Interpretation in `implementation.md` and `tests.md` makes no cross-machine or debug-baseline claims and explicitly documents both the remaining work inside `caret_boundaries` (validation, prefix tables, CFString composed-character scanning, glue mask, binary searches) and the remaining downstream cost in the separate styled layout pass (font creation, styled `CTLine` shaping, metrics, visual geometry).

### 6. Evidence integrity
- `.raven/caret-boundaries-verify.log` is complete through `CARET_BOUNDARIES_OK` and `exit 0` with zero Metal validation diagnostics.
- All 45 `check.py` step logs under `.raven/caret-boundaries.j360undx/logs/` exist and match `summary.json` exit codes.
- All evidence paths in `implementation.md` and `tests.md` are relative (zero absolute paths). Numbers in `implementation.md` match `.raven/caret-boundaries-impl.6AGXDg3s/summary.json`; the sandbox limitations documented in `tests.md` were resolved in the unsandboxed verification run.

## Non-blocking observations
1. In `text/boundaries/check.py`, the module docstring lists gates 7 (`guard`) and 8 (`bench`), while `main()` executes `gate_benchmark` before `gate_no_shaping_guard` so the compiled `bench` binary serves as the `nm -u` positive control; both gates run unconditionally before `CARET_BOUNDARIES_OK`.
2. As documented in `text/boundaries/tests.md`, the inclusive `MAX_TEXT_BYTES` (`1 << 24`) boundary is asserted via `validate_line_text` (the sole limit check inside `caret_boundaries`) while `MAX_TEXT_BYTES + 1` is asserted end-to-end through `caret_boundaries`.
