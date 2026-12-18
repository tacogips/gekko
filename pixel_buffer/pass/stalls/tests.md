# Copy-stall auditor regression and mutation tests

`test_audit.py` in this directory is an independent test layer for
`audit.py`. It does not run Metal, build binaries, read evidence produced
by the benchmark driver, or reuse the real-binary fixtures in `check.py`.
Instead it synthesizes complete `copy-stalls/v1` streams in memory with a
test-side generator, keeps an independent oracle record of every generated
frame, and checks the auditor against known values and targeted mutations
of the synthetic streams and of the auditor source itself.

## Running

Standalone (no evidence directory, no GPU work):

```
python3 -B pixel_buffer/pass/stalls/test_audit.py
python3 -B pixel_buffer/pass/stalls/test_audit.py --summary PATH
```

The runner prints one `PASS`/`FAIL` line per named test plus a final
`REGRESSION_SUMMARY passed=N failed=M total=T` line, exits nonzero if any
test fails, and with `--summary` writes
`{schema, total, passed, failed, passed_names, failures}` as JSON with
checkout and temp paths sanitized out of failure text.

Hooked into `check.py` as step 7b, after the real-binary sandwich controls
and before byte-for-byte restoration verification. `check.py` runs the
file in a subprocess with exit status required to be `0`, binds the
summary at `controls/regression-summary.json` and stdout at
`logs/test-audit.stdout.log` into the evidence manifest
(`controls.regression` with relative paths only), and fails the whole run
if the summary is missing or not fully passing. This adds evidence
requirements; it does not weaken any existing clean-stream audit,
sandwich control, restoration, or re-audit check, and `COPY_STALLS_OK`
still prints only on complete success. No changes were made to
`design.md`, `Timing.lean`, the Odin probes, or `audit.py` itself.

## Coverage (23 named tests)

Unit regressions with hardcoded or independently computed oracles:

- `test_staging_plan_table` — 13 cases for `expected_staging_plan`:
  linear rows vs bulk, alignment 4/16/256/65536 accepted, alignment
  0/2/3/131072, non-unified devices, and `max_buffer_len` one byte below
  the backing size rejected to tiled; small-geometry bulk/rows cases.
- `test_nearest_rank_oracle_and_bounds` — `nearest_rank_index` against a
  `ceil(n*p/100)-1` oracle for 54 `(n, p)` pairs, plus `n=0`, `p=0`,
  `p=101`, and negative `p` rejected as `invalid_rank_args`. This is the
  Python mirror of `CopyStalls.index` in `Timing.lean`.
- `test_scalar_parsers` — integer/float/bool token grammar: leading
  zeros, signs, whitespace, hex, overflow at `2^63`, underflow below the
  field range, `inf`/`nan`/`1e999`, `.5`, `1.`, and `01.0` rejected;
  `2^64-1` accepted where the field allows it.
- `test_summarize_distribution_known_values` — empty (absent counts,
  all-`None` percentiles), singleton, `1..100`, and `[3, 1, 2]`
  distributions including nearest-rank quartiles, IQR, and MAD.

Synthetic-stream acceptance and input mutations, each asserting the
auditor's stable error code:

- `test_synthetic_base_streams_are_accepted` — generated probe-off and
  probe-on streams parse; the generator deliberately uses
  `t0 == prev t6` and `gpu_start == prev gpu_end`, proving both
  boundaries are inclusive (`prev end <= next start` in `design.md`).
- `test_stream_structure_mutations` — empty stream, missing final
  newline, CRLF, blank line, missing trailer, trailing data, dropped
  header field, unknown record tag, swapped record order.
- `test_header_mutations` — every header field class: schema, run/build
  identity charset and length, driver/counters/opt-bench flags, probe
  flag vs expected build kind both ways, dimensions and capacity,
  empty or `MTLDebug*` device/command classes (case-insensitive),
  dirty validation environment, empty device name, and run/build
  binding mismatches.
- `test_validation_mutations` — scene/path identity, dimensions,
  unaligned and unpadded Copy source pitch, IOSurface flag both scenes,
  BGRA byte count, equality flag, SHA-256 shape (uppercase, short),
  and each validation prep field for probe-on Copy plus absent-field
  enforcement for probe-off.
- `test_scene_summary_and_trailer_mutations` — run binding, warmup and
  measured counts, all three teardown flags, trailer schema/run/build,
  and trailer scene/row counts.
- `test_row_schedule_and_identity_mutations` — phase mislabel, pair and
  slot out of range, scene mismatch, BA-parity mode flip, row run/build
  binding, frame-ID gap, duplicate, and zero, and a dropped middle row.
- `test_outer_timestamp_mutations` — negative, leading-zero, and
  overflowing stamps; equal and reversed adjacent outer stamps;
  `t0` one nanosecond before the previous frame's `t6`.
- `test_span_ordering_mutations` — each of the four spans reversed
  individually, each of the three adjacencies overlapped by 1 ns, and
  entry/exit escapes outside the acquisition interval, all with
  residuals recomputed so the charged-plus-residual sum stays plausible.
  Rejection must come from endpoint order (the nine
  `CopyStalls.Copy.Ordered` inequalities), not from sum disagreement.
- `test_residual_mutations_and_zero_span_positive` — residual far off,
  off by one in both directions, leading-zero residual; positives for
  zero-duration resource/lock/unlock spans with all gaps zero and for
  an exact span partition of acquisition with residual 0.
- `test_gpu_mutations` — non-bool validity, zero/inf/nan valid
  endpoints, end equal to or before start, unavailable intervals with
  nonzero or half-zero endpoints, overlap with the previous valid
  interval; positive for the `0.0` zero-pair spelling staying absent
  (`gpu_ms` and both endpoints `None` in the report).
- `test_gpu_coverage_rules` — no valid GPU anywhere, separate-only
  validity (never paired), and the positive minimum: exactly one
  paired AB and one paired BA observation per scene is accepted.

Report-level regressions and tampering:

- `test_prep_path_pitch_bytes_mutations` — prep-mode grammar, fresh-flag
  agreement, unexpected allocation in measured and warmup rows,
  upload geometry, path vs device plan (including bulk on a padded
  pitch and linear on a tiled device), source/destination pitch,
  payload bytes including the padded-pitch byte count, and a synthetic
  tiled-device stream accepted as a positive.
- `test_presence_and_token_mutations` — probe fields present on Direct
  and probe-off rows, and absent/zero/mismatched acquisition tokens on
  probe-on Copy rows (`stale_probe_token`).
- `test_build_report_selection_oracle` — for every build, scene, mode,
  and both rankings (`by_total`, `by_acquisition`), p50/p95/max frame
  IDs, stage values, and paired counterparts are compared against an
  oracle sorted from generator metadata; Copy prep counts (20 warmup
  hits, 200 measured hits, zero fresh allocations), observed plan,
  cross-build validation digests, and AB/BA/combined paired
  acquisition deltas are checked numerically.
- `test_tied_max_and_unavailable_gpu_selection` — two shared Copy-1
  frames tied on dominant total and acquisition select the last frame
  ID under both rankings; the slowest CPU frame with unavailable GPU
  stays selected with GPU fields absent and coverage counts 99/1.
- `test_cross_build_rejections` — SHA-256 mismatch on either scene,
  run-ID mismatch, identical build IDs, device name / unified /
  linear-align / max-buffer mismatches, and swapped
  `build_report` arguments.
- `test_verify_saved_report_tampering` — clean synthetic report
  verifies; tampered frame totals and counterparts, removed p50,
  removed max, swapped stage rows, tampered distributions, paired
  deltas, build comparison, validation digests, interpretation limits,
  and extra top-level keys are rejected with their specific codes;
  non-dict reports are rejected as `report_invalid`.
- `test_summary_markdown_hygiene` — generated summary contains the
  selected max frame and both build sections, ends with a newline,
  and embeds no checkout path or non-finite values.

Seeded source mutants (`test_source_mutants_are_killed`): the test
copies `audit.py` source, applies one textual mutation at a time under
a temp directory (the scratch `TMPDIR` when hooked), and proves the
mutation is detectable — a rank off-by-one (`+99` to `+100`) changes
known ranks, removing the emitted-residual check accepts a corrupted
residual stream, removing the span-adjacency check accepts an
overlapping-spans stream, and removing the probe-presence check accepts
a Direct row claiming probe data, while the real auditor rejects each
mutated input. Mutant anchors must occur exactly once, so an auditor
edit that moves a guarded check fails this test loudly instead of
silently disarming it.

## Not covered here

Real-driver execution, Metal/GPU behavior, binary compile-out symbol
checks, rendered-byte equality of actual frames, and evidence-directory
hygiene remain the job of `check.py` and its sandwich controls over
real binaries; none of that evidence is replaced or weakened by these
synthetic tests. There are deliberately no machine-speed thresholds and
no speedup claims: synthetic timestamps only pin auditor arithmetic,
ordering, selection, and rejection behavior.
