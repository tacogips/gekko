# Caret boundary regression checks

Run `mise run build:raven` and then `mise exec -- python -B text/sweep/check.py .raven/caret-sweep` from the repository root. The benchmark reads the original implementation from commit `9a6769ce57bb3d4916bf6a625ff30b7a8f2f1fe9`. Make sure that commit is available locally.

## Role and independence rule

`text/sweep/independent/main.odin` is a separate consumer of package
`gekko_text`. It does not edit production code
(`text/index.odin`), the frozen contract (`design.md`, `Sweep.lean`,
`sweep.qnt`), or the replay/benchmark/consumer/lean_diff probes.

Its oracle is deliberately not the production rank path. The harness never
calls `scalar_for_unit`, `glue_allowed`, `rank_in`, `caret_sweep_compare`, or
`caret_sweep_check_header` (enforced by gate 6 of `text/sweep/check.py`,
which strips comments and strings from the harness source and rejects those
identifiers in code). Every expected stop list is either:

- a hard-coded list derived by hand from scalar UTF-16 widths (1 for BMP
  scalars, 2 for supplementary scalars) and the glue rules stated in
  `text/index.odin` — no stop before an extender, none after a ZWJ, none
  inside an even regional-indicator pair, both endpoints always allowed —
  for direct `caret_stop_units` cases with hand-supplied native lists; or
- a hard-coded list from the composed clusters named in
  `text/boundaries/design.md` for public `caret_boundaries` cases; or
- a closed-form sequence computed inside the harness itself for the two
  long-line cases (`0..4096` for 4096 ASCII scalars; even offsets
  `0,2,...,2048` for 1024 repetitions of `e` + U+0301).

This complements, and does not replace, the oracle-equivalence tests in
`text/sweep_test.odin` (which compare against `scalar_for_unit` +
`glue_allowed`), the 155-case public consumer, the Lean differential, and
the Quint replay. A defect shared by the production scan and its rank
helper would pass those oracles but fail the hard-coded lists here.

## Harness inventory (58 cases)

The harness counts one case per checked entry and prints
`INDEPENDENT_OK cases=N leaks=0 bad_frees=0` exactly once, only after all
sections pass and the tracking allocator shows zero leaks and zero bad
frees. Sections run in the fixed order below so each mutation in the next
table fails at one deterministic named case.

| Section | Cases | Content |
| --- | ---: | --- |
| 1. Direct valid | 17 | `caret_stop_units` with hand-supplied native lists: dense `abc`, `a😀b`, `e\u0301x`, `a😀\u0301b`, ZWJ run, three-RI run, emoji modifier, keycap, dakuten, leading combining, leading ZWJ, empty; sparse endpoints/masked/midpoints. `dense_decomposed` is the first case containing a masked boundary. |
| 2. Public | 9 | `caret_boundaries` hard-coded: empty, `abc`, emoji-mid, decomposed, two flags, embedded NUL, supplementary CJK, multi-mark cluster, leading combining. |
| 3. Invalid | 26 | Fail-closed with nil result: on `abc` — wrong final total (short/long), wrong start, single-element lists, duplicate zero/accepted, descending, negative, `min(int)`/`max(int)` interiors, exhaustion past total, nil/empty native; masked-surrogate duplicates/descents on `a😀\u0301b`; odd interior offsets inside each regional indicator of `🇦🇧🇨x`; empty-text duplicates; nil table (`.Bad_Input`) and empty table (`.Inconsistent_Ranges`) as distinct header errors. `wrong_end_short` is first; `duplicate_zero` is the first duplicate after only header-rejected entries. |
| 4. Allocation | 2 | Direct-path failure sweep through success on `e\u0301🇯🇵x` (expected `[0,2,6,7]`): every failing limit returns `.Allocation` + nil with zero leaked blocks and zero bad frees, success equals the hard-coded list. Precedence: limits 0–1 mask a later invalid candidate with `.Allocation`; limit 2 reaches the scan and reports `.Inconsistent_Ranges`. |
| 5. Ownership | 1 | Two results from one table: mutating the borrowed native list after the first call and mutating the first result leave the second result equal to the hard-coded list; both released exactly once. |
| 6. Long | 3 | 4096×`a` dense (4097 stops, `units[i] == i`), same line sparse `{0,4096}`, and 1024×(`e`+U+0301) dense (1025 even stops). |

Per-section memory baselines are also checked inside the harness, so a leak
introduced by one section is reported against that section
(`IND_MEM_ERR`), not only at exit.

## Mutation controls (gate 6)

Four additional single-defect mutants are applied only to an isolated copy
of `text/index.odin` inside the evidence directory (the repository tree and
the frozen inputs are never modified). Each mutant must compile cleanly,
fail the independent harness with exit 1 at exactly the expected first
diagnostic, produce no `INDEPENDENT_OK` and no memory-error diagnostic, and
pass again after the isolated copy is restored byte-for-byte. Build
failures, timeouts, and unrelated diagnostics reject the control.

| Mutant | Isolated change | Expected first failure |
| --- | --- | --- |
| `ignore_glue_mask` | Append on every cursor hit (`if allowed[k]` → `if true`) | `IND_MISMATCH_LEN case=dense_decomposed got=4 want=3` |
| `accept_wrong_final_total` | Final-total header check gated on `total < 0` | `IND_INVALID_ACCEPTED case=wrong_end_short err=None want=Inconsistent_Ranges non_nil=true` |
| `accept_duplicates` | Strict-order guard `u <= prev` → `u < prev` in the sweep comparison | `IND_INVALID_ACCEPTED case=duplicate_zero err=None want=Inconsistent_Ranges non_nil=true` |
| `advance_on_equal` | Cursor advance `cur < u` → `cur <= u` in the sweep comparison | `IND_UNEXPECTED_ERR case=dense_abc err=Inconsistent_Ranges` |

These are in addition to the two semantic mutants already enforced by
gate 5 (`drop_final_endpoint`, `accept_surrogate_gap`), which are unchanged.

## How it is hooked into check.py

Gate 6 (`gate_independent_regression_and_mutations`) runs after the
existing semantic-mutation gate (gate 5) and before the no-shaping guard
(gate 7) and benchmark (gate 8); `CARET_SWEEP_OK` is still printed exactly
once, only after every gate including this one succeeds. Gate 6:

1. verifies `text/sweep/tests.md` exists and names `INDEPENDENT_OK` plus
   all four mutant names above;
2. builds and runs the committed harness in-repo with `-vet` at `-o:none`
   and `-o:speed`, requiring the exact marker line with identical case
   counts in both modes (floor: 40 cases; observed: 58);
3. copies the harness into an isolated workspace (rewriting only its
   `import text "../.."` line for the copy), requires a clean isolated
   pass with the same case count, then applies each mutant above in turn
   with the required specific failure and restored pass.

No existing gate, pair count, threshold, or evidence requirement is altered
by gate 6; it only adds work before the single final `CARET_SWEEP_OK`.

## Standalone run (without the full suite)

```sh
odin build text/sweep/independent -vet -o:none -out:<bin> && <bin>
odin build text/sweep/independent -vet -o:speed -out:<bin> && <bin>
```

Both must print `INDEPENDENT_OK cases=58 leaks=0 bad_frees=0` and exit 0.

## Scope limits

- Cursor-advance bounds remain covered by the test-only counter gate
  (gate 4); an external harness cannot read the private counter, so this
  harness checks long sparse/dense correctness instead of advance counts.
- Public-case expectations cover composed clusters whose segmentation is
  named in `text/boundaries/design.md`; full native-segmentation coverage
  for generated combinations stays with the 155-case consumer and the
  prior 175-case boundaries consumer.
- No whole-editor speedup is claimed by these tests; timing remains the
  isolated paired-benchmark gate only.

## Verified measurements

On an Apple M4 running macOS 26.5.2 with Odin dev-2026-12, the debug and optimized builds each passed 130 package tests and 58 independent cases. Six Lean vectors matched the Odin results. Quint replay covered 100 traces of 61 states in each of two runs. Timing used 15 alternating pairs per series with two warmup batches. With 15 samples the reported nearest-rank p95 is the maximum. The results include slower cases and are specific to this run.

| Path and corpus | Reference median / p95 (µs) | Candidate median / p95 (µs) |
| --- | ---: | ---: |
| Intersection, long dense ASCII | 270.3646 / 591.1875 | 119.8281 / 167.3438 |
| Intersection, long dense Japanese | 150.4722 / 447.7083 | 77.8992 / 107.4133 |
| Intersection, emoji | 57.1328 / 65.0521 | 29.0495 / 650.1511 |
| Intersection, sparse synthetic | 89.7777 / 182.6598 | 92.9549 / 229.7188 |
| Public, long ASCII | 410.3888 / 603.4722 | 252.9305 / 911.2153 |

Dense intersection medians improved 2.256× for ASCII and 1.932× for Japanese. Sparse synthetic intersection was the sole median increase. The three p95 increases are shown above. Intersection timings cover glue, allocation, and result consumption with prepared inputs. Public timings cover boundary collection and result consumption.
