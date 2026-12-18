# Tests: Native caret boundaries without shaping

Independent regression and mutation tests for `caret_boundaries`
(see [design.md](design.md) and [implementation.md](implementation.md)).
No existing gate was weakened: the Lean differential, replay negative
control, drop-final-unit semantic mutation, no-shaping guard, and paired
benchmark in `check.py` are unchanged in criteria and order, with two new
gates inserted after the existing semantic mutation (gate 5 regression,
gate 6 regression mutations; subsequent gates renumbered in the docstring
only). `design.md`, `Caret.lean`, `boundary.qnt`, and the existing probes
(`replay/`, `lean_diff/`, `bench/`) were not edited; their SHA-256 digests
still match `.raven/caret-boundaries-contract.json`.

## Files added

| Path | Role |
| --- | --- |
| `text/boundaries/consumer/main.odin` | Standalone public consumer. Compares `caret_boundaries` against the unchanged `line_init` + `line_stops` oracle (count and every offset) for 36 named cases plus a 500-repeat long input plus 140 deterministic generated token combinations; then runs the validation matrix, malformed-native-range cases, an allocator-failure sweep, and ownership/reuse checks, all under a tracking allocator. Prints `CARET_EQUIVALENT cases=N leaks=0 bad_frees=0` exactly once after all assertions and cleanup. |
| `text/boundaries_test.odin` | The same matrix as six in-package tests (`boundaries_equivalent_named_matrix`, `boundaries_generated_equivalence`, `boundaries_validation_matrix`, `boundaries_allocation_failure_sweep`, `boundaries_malformed_native_ranges`, `boundaries_ownership_and_reuse`) so `odin test text` covers it in the debug suite. |
| `text/boundaries/check.py` (extended) | New gates 5 and 6 below. |

## Consumer coverage

- Named equivalence: empty, ASCII, space, embedded NUL, NUL-only, encoded
  U+FFFD, emoji, supplementary-plane scalars, decomposed accents, kana with
  combining dakuten (U+3099/U+309A), emoji modifiers, ZWJ families
  (leading/trailing ZWJ, ZWNJ), variation selectors, keycap, flag pairs and
  odd regional-indicator runs, RTL Hebrew and Arabic, mixed scripts,
  precomposed and ASCII ligatures, Hangul Jamo, Thai and Devanagari
  combining sequences, leading/trailing spaces, Japanese, and a lone
  combining mark.
- Generated equivalence: 140 cases from a fixed-seed token pool
  (deterministic across debug/speed and across runs).
- Validation: eight invalid-UTF-8 inputs (0xFF, overlong NUL, encoded
  surrogate, above U+10FFFF, truncated sequences, stray continuation,
  invalid after a valid prefix), all seven hard breaks (LF, VT, FF, CR,
  NEL, LS, PS, plus at-end and CRLF forms), the flag-plus-combining case
  below, the exact byte limit accepted by the validation step, and
  over-limit (`MAX_TEXT_BYTES + 1`) rejected end-to-end as `.Too_Large`
  with nil retained. An end-to-end call at exactly 2^24 scalars is not run:
  its prefix tables and per-scalar native queries dominate the check, so
  the limit step that runs first inside `caret_boundaries` is asserted
  directly and the over-limit rejection is asserted through the public API.
- Malformed native ranges fed to `caret_stop_units`: nil, empty, first not
  zero, last not total, duplicate (including at the end), decreasing,
  negative, surrogate-misaligned, and past-total lists, plus a nil table;
  each must return nil with `.Inconsistent_Ranges` (`.Bad_Input` for the
  nil table) and zero leaks.
- Allocator-failure sweep: a failing allocator wrapping the tracking
  allocator, failing after `limit` allocations/resizes for
  `limit = 0, 1, ...` on a 48-repeat mixed input whose native list grows
  repeatedly. Every failure must be nil + `.Allocation` with zero leaks;
  the first success must equal the `line_init` oracle offsets exactly.
- Ownership/reuse: two live results from one input, mutation of the input
  buffer after return, mutation of one result, deletion order, and reuse
  after cleanup.

### Both-fail finding (pre-existing, asserted, not changed)

Generated combinations containing a combining mark after a
regional-indicator pair (minimal case `"🇯🇵\u0301"`) fail in
`line_init` itself with `.Inconsistent_Ranges` — the native composed
range is not scalar-aligned — and `caret_boundaries` fails identically.
The consumer counts these separately (`BOTH_FAIL cases=N`), asserts the
identical nil + `.Inconsistent_Ranges` outcome with zero leaks, and does
not count them as equivalence cases or skip them silently. This run:
2 of 177 attempted equivalence cases.

## Mutation controls

Existing gate 4 (drop final returned unit, harness-based) is unchanged.
Gate 6 adds three isolated-copy mutants driven by the consumer binary;
each requires original pass, the exact diagnostic and exit below, no
`CARET_EQUIVALENT` line, and restored pass:

| Mutant | Target | Exit | Exact diagnostic |
| --- | --- | --- | --- |
| `value_plus_one` (every returned offset + 1) | copied `text/boundaries.odin` | 1 | `EQUIV_MISMATCH_VAL case=empty index=0 got=1 want=0` |
| `hard_break_dropped` (hard-break rejection removed) | copied `text/index.odin` | 1 | `VALIDATION_MISMATCH case=hard_break_lf want=Hard_Break got=None non_nil=true` |
| `leaked_copy` (successful result also copied and never freed) | copied `text/boundaries.odin` | 3 | `MEM_ERR case=empty leaks=1 bad_frees=0` |

Mutations are applied only to copies under the evidence directory; the
repository copies are byte-restored and verified after each mutant.

## Verification evidence

Environment: Apple M4, macOS 26.5.2, `odin dev-2026-12-nightly:709b1cf`,
Lean 4.36.0, quint 0.35.0 (single machine; no cross-machine timing claims).

Commands observed in this session:

- Consumer debug and `-o:speed` builds, both exit 0:
  `BOTH_FAIL cases=2`, `SWEEP_OK attempts=12`,
  `CARET_EQUIVALENT cases=175 leaks=0 bad_frees=0` (36 named + long_growth
  + 140 generated attempted, 175 equivalence passes, 2 both-fail).
  Evidence (relative to the run's evidence root, removed after recording;
  rerun the command below to regenerate):
  `.cb-evidence.0GuIHvYJ/logs/018-consumer-debug-run.log`,
  `.cb-evidence.0GuIHvYJ/logs/020-consumer-speed-run.log`,
  `.cb-evidence.0GuIHvYJ/summary.json` (`regression` section).
- Filtered in-package tests
  (`odin test text -define:ODIN_TEST_NAMES=gekko_text.boundaries_*,...`):
  exit 0, `Finished 6 tests ... All tests were successful.`
- Full `odin test text` in this sandbox: 126 tests, 24 failures, all
  `renderer_init: stage device: no Metal device available` in pre-existing
  GPU/composite/interleave tests; none of the six `boundaries_*` tests
  failed. The sandbox has no Metal device, so the full-suite pass is
  unverified here and must be rerun unsandboxed.
- Integrated `check.py` run (all gates except the Lean differential, see
  below) to a fresh evidence directory, exit 0:
  existing replay negative control (step 12, `units` and `calls`),
  existing semantic mutation (`MISMATCH_LEN case=abc got=3 want=4`),
  regression (cases=175 in both modes, identical counts),
  regression mutations (exact diagnostics above;
  `.cb-evidence.0GuIHvYJ/logs/024-regmut-value_plus_one-mutant-run.log`,
  `028-...hard_break_dropped...`, `032-...leaked_copy...`),
  paired benchmarks (strictly lower new medians: ascii_4096
  502687.510 us vs 659.812 us, long_japanese 44750.938 us vs 305.490 us,
  mixed_grapheme 53935.484 us vs 411.776 us; raw pairs in
  `.cb-evidence.0GuIHvYJ/bench/results.txt`), and the no-shaping guard
  (14 transitive procs, 0 forbidden symbols in the dead-stripped probe).
- Full `check.py` as written could not complete its Lean gate in this
  sandbox: `raven lean olean` fails with
  `PermissionError: ... '.raven/audit/run.wyebg5em'` because `.raven` is a
  symlink outside the sandbox writable roots. That gate is unchanged and
  previously passed (see implementation.md); rerun unsandboxed:
  `mise run test:text`, `mise run verify:packages`, and
  `mise exec -- python -B text/boundaries/check.py <fresh-evidence-dir>`
  (expect `CARET_BOUNDARIES_OK`). `verify:packages` in this sandbox
  checked 191 production files (consumer included) before failing on the
  same `.raven` temp-write restriction.
- Contract digests for `design.md`, `Caret.lean`, and `boundary.qnt`
  verified unchanged against `.raven/caret-boundaries-contract.json`
  after all runs.

## Remaining cost

Unchanged from implementation.md: within `caret_boundaries`, callers still
pay for validation, prefix tables, CFString segmentation, glue and binary
searches. The separate styled layout pass (font creation, CTLine shaping,
metrics, visual geometry) still runs independently downstream and is not
measured or accelerated by these tests.
