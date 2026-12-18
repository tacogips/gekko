# Implementation: Linear caret stop intersection

## Production change and package boundary

Updated only the sequential intersection in `text/index.odin` relative to Gekko `9a6769ce57bb3d4916bf6a625ff30b7a8f2f1fe9`:

- **Preserved ABI and imports**: `package gekko_text` keeps its exported declarations, signatures, error codes (`.Bad_Input`, `.Inconsistent_Ranges`, `.Allocation`), and direct imports (`base:runtime`, `core:math`, `core:unicode/utf8`) unchanged. Random-access functions (`rank_in`, `scalar_for_unit`, `table_byte_to_utf16`, `table_utf16_to_byte`), `glue_allowed`, native Core Foundation composed-range enumeration (`native_boundaries`), `caret_boundaries`, `line_init`, `build_stops`, and `line_stops` remain unchanged. No font, Core Text, Core Graphics, or Metal work enters `caret_boundaries`.
- **Monotone cursor scan (`text/index.odin`)**:
  - `@(private) caret_sweep_check_header` validates `table != nil` (`.Bad_Input`), non-empty `table.units` and `native`, `native[0] == 0`, and `native[len(native)-1] == table.units[len(table.units)-1]` (`.Inconsistent_Ranges`) before any allocation.
  - `@(private) caret_sweep_compare` (`#force_inline`) performs one bounds-checked comparison between the current native offset `u` (strictly greater than `prev`) and `units[cursor]` using direct signed comparisons (no arithmetic on untrusted offsets, no `#no_bounds_check`). It returns `.Advance` when `units[cursor] < u`, `.Hit` when `units[cursor] == u`, and `.Reject` on `u <= prev`, cursor exhaustion (`cursor >= len(units)`), or a gap (`units[cursor] > u`, including surrogate interiors).
  - `caret_stop_units` builds `glue_allowed` (deferring `delete(allowed, allocator)`), reserves `out` for `len(native)` (deferring `delete(out)`), scans `native` with a single monotone cursor `k` starting at `0` (`prev := -1`), appends `u` only when `allowed[k]` on `.Hit`, and copies `out[:]` into an exact-length caller-owned `result` slice. Any error returns `nil` and releases all temporary buffers in LIFO order.
  - **Trusted table preconditions**: Populated tables come from `index_table_init` on the same immutable text (guaranteed by both `caret_boundaries` and `build_stops`), providing `n+1` strictly increasing UTF-16 prefixes starting at `0` with positive steps 1 or 2 bounded by `MAX_TEXT_BYTES = 1 << 24`. All untrusted `native` inputs remain runtime-checked and fail closed.
  - **Test-only advance counters**: Gated behind `@(private) SWEEP_COUNT_ADVANCES :: #config(SWEEP_COUNT_ADVANCES, false)` and `when SWEEP_COUNT_ADVANCES { @(private) sweep_last_advances: int }`, adding zero state or instructions in default and `-o:speed` builds while letting `text/sweep_test.odin` assert exact advance bounds (`<= len(table.units)` unconditionally, `<= len(table.units) - 1` on success).
- **Frozen contract unchanged**: `text/sweep/design.md`, `text/sweep/Sweep.lean`, and `text/sweep/sweep.qnt` match `.raven/caret-sweep-contract.json` byte-for-byte.

## Components added

| Path | Role |
| --- | --- |
| `text/index.odin` | Replaced per-boundary `scalar_for_unit` binary searches inside `caret_stop_units` with `caret_sweep_check_header` + `#force_inline` `caret_sweep_compare` monotone cursor loop and `#config(SWEEP_COUNT_ADVANCES, false)` test counter. |
| `text/sweep_test.odin` | Unit tests verifying oracle equivalence against `scalar_for_unit` + `glue_allowed` (dense, endpoints, sparse subsets, long lines), all invalid input classes (nil/empty table, empty/wrong-endpoint native, duplicates including masked-offset duplicates, descending, negative, `min(int)`/`max(int)`, surrogate interiors, exhaustion), allocation-failure sweeps and precedence, and executable cursor-advance bounds when compiled with `-define:SWEEP_COUNT_ADVANCES=true`. |
| `text/sweep/replay/sut/{index.odin,bridge.odin}` | Replay-local bridge (`index.odin -> ../../../index.odin` relative symlink + thin `bridge.odin`) exposing the private production header check and single-comparison step to `text/sweep/replay` without altering `package gekko_text`'s exported ABI. |
| `text/sweep/replay/main.odin` | Production Quint replay driver for `text/sweep/sweep.qnt` (`RAVEN_RUNNER=text/sweep/replay`). Dispatches only `op` and fixture `arg`, executes the shared production `caret_sweep_check_header` and `caret_sweep_compare`, cross-checks every terminal (`done` / `failed`) state against full `caret_stop_units`, compares all 7 model fields (`op`, `arg`, `phase`, `pos`, `cursor`, `units`, `error`), and enforces zero tracked leaks/bad frees on replacement, divergence, and trace end. |
| `text/sweep/consumer/main.odin` | External importing consumer comparing `caret_boundaries` against `line_init` + `line_stops` for 155 independent cases (named matrix including empty, NUL, Japanese, RTL, flags, ZWJ, modifiers, combining marks, ligatures, long lines, plus 120 generated combinations), sparse native stops against public `scalar_for_unit` + `glue_allowed`, invalid inputs, and allocation-failure sweeps; emits `SWEEP_EQUIVALENT cases=155 leaks=0 bad_frees=0` only with measured clean ownership. |
| `text/sweep/lean_diff/main.odin` | Executes real `index_table_init` + `caret_stop_units` (and public `caret_boundaries`) on all 6 `Gekko.Text.Sweep.vectors` cases with tracked zero-leak verification. |
| `text/sweep/bench/main.odin` | Isolated benchmark harness compiled identically with `-vet -o:speed` against reference `9a6769ce57bb3d4916bf6a625ff30b7a8f2f1fe9` and candidate `text/index.odin`, supporting `--preflight` full-list equality validation (`native=<count>` on `intersect`, `native=n/a` on `public` where pre-glue `native_boundaries` is not exposed) and `--sample` timing for both `intersect` (prepared tables/native outside timer) and `public` (`caret_boundaries`) paths. |
| `text/sweep/independent/main.odin` & `text/sweep/tests.md` | Separate 58-case hard-coded-expectation harness (never calling `scalar_for_unit`, `glue_allowed`, or `rank_in`) and its inventory/mutation documentation. |
| `text/sweep/check.py` | Independent verification harness accepting an empty or partially populated evidence directory outside the repository working tree (or under `.raven`), rejecting repo-tree evidence directories outside `.raven` before creating them, writing into a fresh `check.*` subdir inside it, and using `scripts/odin_paths.py` per-checkout scratch cleaned up on exit. Runs all 8 gates in order: (1) tools/contract/symlink, (2) fresh Lean differential vector comparison, (3) 100 Quint replays + observable corruption controls, (4) instrumented advance-counter and allocation-failure tests, (5) isolated semantic mutation controls, (6) independent regression harness + 4 isolated semantic mutants, (7) no-shaping guard, and (8) isolated `-o:speed` paired alternating benchmarks; emits `CARET_SWEEP_OK` once only after all gates succeed. |

## Resolution of design-review notes

1. **Shared step helper without ABI changes**: Kept `caret_sweep_check_header` and `caret_sweep_compare` `@(private)` in `text/index.odin` and exposed them via `text/sweep/replay/sut/` (`index.odin -> ../../../index.odin` + `bridge.odin`). Because Odin forbids two separate package directories from declaring `package gekko_text` in one binary, `text/sweep/replay/main.odin` imports only `sut` (which compiles the real symlinked `text/index.odin`) and cross-checks terminal states against `sut.caret_stop_units`; `check.py` asserts `replay/sut/index.odin` is a symlink resolving (`samefile`) to `text/index.odin`.
2. **Test-only advance counters**: Gated behind `#config(SWEEP_COUNT_ADVANCES, false)` with `@(private)` storage; verified zero impact on default/`-o:speed` builds and `tests/imports`, and verified 10 dense/sparse/empty/gap/exhaustion/invalid counter assertions under `-define:SWEEP_COUNT_ADVANCES=true`.
3. **Fresh Lean differential without mutating frozen inputs**: `check.py` publishes oleans into `<work>/lean/olean` via `RAVEN_LEAN_OLEAN` and evaluates `Gekko.Text.Sweep.vectors` via a temporary driver with `LEAN_PATH=<work>/lean/olean`, preserving exact contract SHA-256 digests.
4. **Isolated baseline and semantic mutation copies**: Reference `9a6769ce57bb3d4916bf6a625ff30b7a8f2f1fe9` benchmark workspaces and mutation workspaces live strictly inside `<evidence>/check.*`; the mutation harness checks against independent expected stop lists (since both `caret_boundaries` and `line_init` call `caret_stop_units`) and invalid-rejection controls.
5. **Scope, edge cases, and package verification**: All changes stay within `text/index.odin`, `text/sweep_test.odin`, and `text/sweep/`; masked-offset duplicates (`[0,3,3,5]` on `a😀\u0301b`), extreme signed offsets (`min(int)`, `max(int)`), and `mise run verify:packages` are verified.

## Verification results

Environment (single machine, macOS):
- OS: `macOS 26.5.2 (25F84)`
- Hardware: `Apple M4`, `32 GiB` (`34359738368` bytes)
- Toolchain: `odin version dev-2026-12-nightly:709b1cf`, `Lean 4.36.0`, `quint 0.35.0`
- Evidence directory: `.raven/caret-sweep-fix.b8ERTtqq/` (`check.py` run: `.raven/caret-sweep-fix.b8ERTtqq/check.1wah3kxr/`)

Commands executed:
- `mise exec -- python -B text/sweep/check.py .raven/caret-sweep-fix.b8ERTtqq` -> exit `0`, printed `CARET_SWEEP_OK` once (full report: `.raven/caret-sweep-fix.b8ERTtqq/check.1wah3kxr/summary.json`):
  - **Tools, contract, and path guard** (`logs/001-odin-version.log` .. `005-sysctl.log`): verified pinned toolchain, frozen contract SHA-256 integrity, `replay/sut/index.odin` symlink, and absence of `#no_bounds_check`. Separate negative control confirmed `check.py` rejects repo-tree paths outside `.raven` (`bad-evidence-dir`, `.`, `text/sweep/bad-ev`) with exit `1` before creating any directory.
  - **Lean differential** (`logs/006-lean-olean.log` .. `009-lean-diff-run.log`): 6/6 rows matched between `Gekko.Text.Sweep.vectors` and production `index_table_init` + `caret_stop_units`: `[0]`, `[0,1,3,4]`, `[0,2,3]`, `[0,4,8]`, `[0,2,3]` (all `.None`, non-nil), and row 5 `[]` encoding `nil` + `.Inconsistent_Ranges` on `😀\u0301` with `[0,1,3]`; public `caret_boundaries` matched and `MEM leaks=0 bad_frees=0`.
  - **Quint replay + negative controls** (`logs/010-quint-replay-100.log` .. `015-replay-ctrl-corrupt-cursor.log`): `RAVEN_RUNNER=text/sweep/replay .raven/raven quint test text/sweep/sweep.qnt safe 100 60 12345` passed (`Replayed 100 traces`). Standalone control passed on unmodified trace (`Replayed 1 traces`); corrupting `units` and `cursor` at step 31 each exited `1` with zero memory errors reporting `step 31` and `field units:` / `field cursor:`.
  - **Advance bounds & allocation failures** (`logs/016-sweep-counter-tests.log`): `odin test text -vet -o:none -define:SWEEP_COUNT_ADVANCES=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` passed all 4 sweep tests with `SWEEP_ADVANCE_COUNTERS_OK checked=10`.
  - **Isolated semantic mutations (gate 5)** (`logs/017-mut-original-build.log` .. `026-mut-accept_surrogate_gap-restored-run.log`):
    - Clean original pass (`MUTATION_HARNESS_OK`).
    - `drop_final_endpoint`: compiled cleanly, failed with exit `1` and `MISMATCH_LEN case=abc got=3 want=4`, restored pass (`MUTATION_HARNESS_OK`).
    - `accept_surrogate_gap`: compiled cleanly, failed with exit `1` and `INVALID_ACCEPTED case=surrogate_interior err=None`, restored pass (`MUTATION_HARNESS_OK`).
  - **Independent regression & mutations (gate 6)** (`logs/027-independent-none-build.log` .. `048-indmut-advance_on_equal-restored-run.log`):
    - In-repo `-o:none` and `-o:speed` runs both exited `0` (`INDEPENDENT_OK cases=58 leaks=0 bad_frees=0`), isolated clean run matched (`cases=58`), and all 4 isolated mutants (`ignore_glue_mask`, `accept_wrong_final_total`, `accept_duplicates`, `advance_on_equal`) compiled cleanly, failed with exit `1` at their exact named diagnostics with zero memory errors, and passed after restoration (`INDEPENDENT_REGRESSION ok cases=58 mutants=4 restored=pass`).
  - **No-shaping guard (gate 7)** (`logs/049-probe-build.log` .. `052-probe-otool.log`): `text/index.odin` imports `["base:runtime", "core:math", "core:unicode/utf8"]`, `text/boundaries.odin` imports `["core:sys/darwin/CoreFoundation"]`, 14 transitive procs from `caret_boundaries` with zero `CT`/`CG`/`MTL` references, `caret_stop_units` no longer calls `scalar_for_unit` or `rank_in`, and dead-stripped `-o:speed` probe linked 0 forbidden CoreText/CoreGraphics/Metal symbols.
- `mise run test:text` -> exit `0` (`Finished 130 tests in 6.726313s. All tests were successful.` plus all 6 Lean proofs: `Index`, `Composite`, `Placement`, `Prepared`, `Interleave`, `Styled`).
- `mise run verify:packages` -> exit `0` (`Darwin imports checked in 204 production files` — 203 prior production files plus `text/sweep/independent/main.odin`, zero stray repo-root files; `text` closure `["metal", "text"]`; `tests/imports` passed).
- `odin build text/sweep/consumer -vet -o:none` + run -> exit `0` (`SWEEP_EQUIVALENT cases=155 leaks=0 bad_frees=0`).
- `odin build text/sweep/consumer -vet -o:speed` + run -> exit `0` (`SWEEP_EQUIVALENT cases=155 leaks=0 bad_frees=0`).
- `odin build text/boundaries/consumer -vet -o:speed` + run -> exit `0` (`BOTH_FAIL cases=2`, `SWEEP_OK attempts=12`, `CARET_EQUIVALENT cases=175 leaks=0 bad_frees=0`).

## Paired `-o:speed` benchmark results

Isolated `-vet -o:speed` binaries (`bench-orig` built from exact `9a6769ce57bb3d4916bf6a625ff30b7a8f2f1fe9:text/index.odin`; `bench-cand` built from current `text/index.odin`) with identical harness, compiler, settings, machine, inputs, and allocator. Preflight verified byte-for-byte equality of every output offset list, checksum, and `MEM leaks=0 bad_frees=0` across all 13 `(path, corpus)` series before timing. Each series ran `15` alternating pairs (`orig_first` on even pairs, `cand_first` on odd pairs) after `warmup=2` batches; every sample verified its FNV-1a output checksum. Batch sizes keep each process invocation inside the ~1–4 ms unthrottled macOS burst window. Raw samples and full logs: `.raven/caret-sweep-fix.b8ERTtqq/check.1wah3kxr/bench/results.txt` and `raw_samples.json`.

### Intersection path (`caret_stop_units`, table and native list prepared outside timer)

| Corpus | Bytes | Scalars | UTF-16 | Native | Stops | Pairs | Batch | Orig median (us) | Orig p95 (us) | Cand median (us) | Cand p95 (us) | Orig / Cand | Regression | Checksum |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| `long_ascii` | 4096 | 4096 | 4096 | 4097 | 4097 | 15 | 8 | 262.839 | 604.406 | 119.760 | 131.828 | 2.195x | no | `0xa4376b978d9ad7df` |
| `long_japanese` | 6048 | 2016 | 2016 | 2017 | 1807 | 15 | 12 | 168.174 | 603.444 | 78.042 | 99.854 | 2.155x | no | `0xb1c672e0622118fd` |
| `emoji` | 3120 | 864 | 1488 | 865 | 433 | 15 | 16 | 55.318 | 70.919 | 31.161 | 35.669 | 1.775x | no | `0x5464a8251d5493af` |
| `combining` | 3840 | 1632 | 1632 | 1633 | 865 | 15 | 16 | 83.758 | 124.057 | 46.177 | 79.008 | 1.814x | no | `0x309f4ad9dd79d95f` |
| `short` | 18 | 10 | 11 | 11 | 10 | 15 | 512 | 0.594 | 0.726 | 0.495 | 0.511 | 1.199x | no | `0x88d9c676b26a7649` |
| `sparse_clusters` | 3968 | 2048 | 2048 | 129 | 129 | 15 | 32 | 17.522 | 22.079 | 16.087 | 16.483 | 1.089x | no | `0xd275dd8ad9fed5df` |
| `sparse_synthetic` | 4096 | 4096 | 4096 | 17 | 17 | 15 | 12 | 89.785 | 108.375 | 92.826 | 118.597 | 0.967x | **yes** | `0x4abf41e4a3a3c39f` |

### Public end-to-end path (`caret_boundaries`; pre-glue native count is internal and reported as `native=n/a` in logs, omitted from JSON)

| Corpus | Bytes | Scalars | UTF-16 | Stops | Pairs | Batch | Orig median (us) | Orig p95 (us) | Cand median (us) | Cand p95 (us) | Orig / Cand | Regression | Checksum |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| `long_ascii` | 4096 | 4096 | 4096 | 4097 | 15 | 6 | 404.667 | 507.778 | 254.451 | 283.896 | 1.590x | no | `0xa4376b978d9ad7df` |
| `long_japanese` | 6048 | 2016 | 2016 | 1807 | 15 | 6 | 475.903 | 569.222 | 421.667 | 469.555 | 1.129x | no | `0xb1c672e0622118fd` |
| `emoji` | 3120 | 864 | 1488 | 433 | 15 | 8 | 202.453 | 212.974 | 191.542 | 219.839 | 1.057x | no | `0x5464a8251d5493af` |
| `combining` | 3840 | 1632 | 1632 | 769 | 15 | 8 | 234.057 | 256.016 | 209.594 | 222.854 | 1.117x | no | `0x6a2d88ea1dc50c7f` |
| `short` | 18 | 10 | 11 | 10 | 15 | 128 | 2.809 | 3.217 | 2.725 | 24.898 | 1.031x | no | `0x88d9c676b26a7649` |
| `sparse_clusters` | 3968 | 2048 | 2048 | 129 | 15 | 8 | 90.734 | 92.370 | 85.703 | 106.047 | 1.059x | no | `0xd275dd8ad9fed5df` |

### Regression disclosure and scope of speedup

- **Disclosed regression**: On `intersect` for `sparse_synthetic` (4096 ASCII scalars with only 17 synthetic native stops, 256x sparsity), the candidate median is `92.826 us` vs `89.785 us` for the original (`0.967x`, `+3.041 us` / `+3.4%`). This matches the asymptotic trade-off: binary search performs `O(m log n)` (`17 * ~13 ≈ 221` comparisons) whereas the monotone scan performs `O(n + m)` (`4096` cursor advances), both amortized against ~80–85 us of `glue_allowed` scanning. On realistic combining-cluster sparsity (`sparse_clusters`, 129 stops over 2048 scalars), the monotone scan is `1.089x` faster (`16.087 us` vs `17.522 us`).
- **Tail p95 outliers**: Occasional single-pair OS scheduling spikes appear in p95 (e.g. `short` public cand pair 13 at `24.898 us` vs median `2.725 us`, `long_ascii` intersect orig pair 6 at `604.406 us` vs median `262.839 us`, and `long_japanese` intersect orig pair 3 at `603.444 us` vs median `168.174 us`); all 15 raw pairs are preserved unedited in `bench/results.txt` and `bench/raw_samples.json`.
- **Scope**: Both required long dense corpora achieve strictly lower intersection medians (`long_ascii` `2.195x`, `long_japanese` `2.155x`) as well as end-to-end `caret_boundaries` improvements (`1.590x` and `1.129x`). These measurements apply strictly to `caret_stop_units` and `caret_boundaries`; downstream font creation, Core Text shaping, layout, and rendering costs remain unchanged and no whole-editor speedup is claimed.
