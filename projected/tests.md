# Projected pass — independent tests

Test-step deliverable. Production code is unchanged by this step:
`projected/projected.odin`, `projected/encode.odin`,
`projected/lifetime/lifetime.odin`, `projected/shaders.metal`,
`projected/consumer/`, `projected/replay/` and `projected/controls.py`
were not modified, and neither were the pinned contract inputs
`projected/design.md`, `projected/proofs/Projected.lean`,
`projected/lifetime.qnt` (the verify gate hashes all three).

## Status: pending execution

This step used file reading/editing tools only, so **no test has been run
yet and there is no pass/fail result to report**. The separate Riela
verify step must run `.riela/workflows/projected-pass/verify.py`, which
logs to `.raven/projected-pass-verify.log`. Nothing below is evidence of
a passing run; it is the coverage that run must execute. If a check
below fails under the gate, the failure localizes by the test name in
the log (every loop asserts with `testing.expectf` naming its inputs).
The first verify log (`.raven/projected-pass-verify.log`) failed at the
`deps.py projected/consumer` build on production compile errors since
fixed; the slice-shape and wrong-thread tests above are the regression
coverage for that failure class (malformed slice headers rejected
before indexing; thread probe against the current `core:thread`
signature).

## New file

`projected/projected_independent_test.odin` (`#+test`, package
`gekko_projected` — in-package tests next to the existing
`projected/projected_test.odin`, whose helpers `test_texture`/
`test_plane` and fault seams are reused, not duplicated). Oracles are
transcribed from `design.md`, `proofs/Projected.lean` and `lifetime.qnt`,
not from the production implementations they check.

## Coverage added

Numerical (`checked_bytes`, `checked_axis`, `clamp_box`, float rules):

- `test_ind_checked_bytes_grid` — full grid over negative/zero/boundary/
  `i64`-extreme p, c, cap against an independently formulated oracle
  (per-operand bound, then sum), the Lean `write_bounds` consequences
  (multiple of 128, `<= 8388608`, `sum <= cap`), the Lean
  `split_ranges` offsets for every connector index, 3000 deterministic
  LCG cases, and the exact 65536 saturation edge.
- `test_ind_axis_clamp_membership` — brute-force membership oracle
  (count of x with `a<=x<b` and `0<=x<size`) for a, b in -3..12 and
  sizes {0,1,5,10}, on both axes: the Lean `scissor` characterization,
  plus full-i32-domain extremes (the contracted clip domain: `clip_ok`
  rejects wider edges before `clamp_box` in preflight, so the i64
  subtraction cannot wrap on contracted inputs), a full-domain box
  filling the extent, and reversed/edge-touching boxes.
- `test_ind_float_bit_classes` — all exponent classes x mantissa/sign
  classes against the IEEE-754 classification; one-ulp boundaries for
  w in [1/256, 256] and |x|,|y|,|z| <= 65536; subnormal/NaN rejection;
  signed-zero acceptance; clip edges at and one past the i32 domain.
- `test_ind_plane_segment_rules` — premultiplied counterexamples
  (`r>a`, `g>a` with every channel in [0,1]), rgb==a boundary, NaN and
  subnormal channels; plane UV one-ulp-over-1, signed-zero UV/opacity,
  subnormal opacity, degenerate vs reversed clips.
- `test_ind_map_code_saturation_abi` — full `map_code` table for op
  classes 0/3/4 plus unknown codes; `sat_add` at `u64` saturation
  (exact fill is not overflow, overflow is sticky); `extent_code`
  values; Instance ABI size/alignment/lane offsets 0/16/112.
- `test_ind_perspective_blend_oracles` — f64 derivation of the exact
  constants the Metal consumer asserts: perspective-correct UV
  `(s/2)/((1-s)+s/2)` vs affine at s = 0.25/0.5/0.75, and the
  premultiplied source-over results for the consumer's semi-transparent
  (105,60,40,255) and half-opacity (115,25,20) cases. Device sampling
  itself remains consumer evidence under the gate.

Lifetime reducer (`projected/lifetime/lifetime.odin` vs Quint oracle):

- `test_ind_reducer_exhaustive_table` — every phase x op x token
  {0,1,2,3} x obs {0,1,2} x other-slot {idle,busy} (840 cases)
  compared field-by-field (code, slots, pins, live, status, legal)
  against a transcription of Quint `result`/`advance`/`applyEvent`.
- `test_ind_reducer_counterexamples` — stale/zero/future-token polls
  never release a submitted pin (Lean `pinned`); matching-token
  terminal error retires exactly once (duplicate poll is Busy, not a
  second GPU error); obs-0 cancel preserves phase/gen in Reserved,
  Encoded and Discard; refused submit pins nothing, double submit
  cannot re-pin; discard reachable only from Reserved via op 5;
  allocation-failure precedence Busy > Exhausted > obs-0; destroy busy
  from either slot, then Closed (code 7) for every op; out-of-range
  slot index leaves the whole state byte-identical; unknown ops 7/-2
  are Busy (matching token) or Stale (wrong token) with no slot change.
- `test_ind_directed_qnt_traces` — `reverseTest`, `cancelPendingTest`,
  `discardTest`, `exhaustionTest` transcribed from `lifetime.qnt`
  `run` blocks with their expected status codes, replayed through the
  production reducer (Quint executes the same traces in the gate).
- `test_ind_reducer_fuzz_invariants` — 6000 randomized events (ceiling
  4) + 800 (ceiling `u64` max), deterministic LCG, comparing every
  field against the oracle each step and asserting Quint `safe`
  (pin held iff Submitted with matching gen/extent, generations
  monotone and `<= ceiling`, generation/extent changes only on a
  successful acquire by exactly one).

Ownership and dispatch:

- `test_ind_dispatch_precedence` — device-free, on a hand-built
  `State`: nil/copied handles are Owner with zero `Stats`; corrupted
  thread is Owner; nil state is Closed; init on a live handle is Busy
  before argument validation; token owner beats all stale fields;
  `pass_id`/slot-range/gen mismatches are Stale (slot 2/999/negative
  prove range-before-index); correct token at the wrong phase is Busy,
  including `encode` with a nil frame (phase precedes preflight).
- `test_ind_metal_ownership_counters` — real Metal: busy `destroy`
  leaves the token usable; reacquire at the same extent reuses depth
  and makes the previous token Stale for cancel/submitted/complete/
  encode; sum-over-capacity (3 planes + 2 links at capacity 4) and
  nil-frame encodes are Capacity/Bad_Input with zero counter movement
  and the reservation intact; extent change 8->16->8 allocates a new
  depth each time (allocations 3, reuses 1, exactly); `submitted`
  before commit is Pending and counts nothing, cancel-before-commit
  releases, duplicate `submitted`/`complete` are Busy, submitted
  gauge/peak move exactly once and drain to zero with
  `terminal_failures == unsafe_reuse == 0`; slot independence under
  churn; destroy + reinit at the same address issues a fresh
  `pass_id`, zeroes counters, and stales the old token.
- `test_ind_slice_shape_regression` — forged slice headers
  (`runtime.Raw_Slice`, the atlas/review_test.odin idiom): nil-data
  len-1 and negative-length plane and link slices are Bad_Input with
  zero counter movement and the reservation intact, and the same
  reservation then encodes and cancels cleanly.
- `test_ind_alias_precedence_repeated_source` — alias scan (stage 4)
  beats source-class rejection (stage 6: the aliased target here has
  RenderTarget-only usage), geometry validation (stage 7: bad opacity
  on the aliasing plane still yields Alias), and Empty (offscreen clip
  on the aliasing plane still yields Alias); a good plane followed by
  an aliasing plane is Alias. The same source twice is legal: two
  draws, 256 uploaded bytes, balanced pins (cancel then destroy).
- `test_ind_submit_after_completion` — `submitted` after
  `waitUntilCompleted` accepts Completed evidence, counts the gauge
  exactly once (submitted 1, current/peak 1), duplicate is Busy, and
  `complete` then drains the gauge with no terminal failure.
- `test_ind_wrong_thread_handle` — real spawned thread
  (`core:thread`, `proc(rawptr)` — the regression form from the first
  verify log) calling `stats` on a live handle gets Owner; the owning
  thread still succeeds afterwards.
- `test_ind_acquire_precedence` — device-free on a fake state: bad
  extent on a Reserved slot is Bad_Input (bounds precede Busy);
  generation at the u64 ceiling is Exhausted with a zero token and no
  wrap.
- `test_ind_reducer_ceiling_wrap` — reducer at ceiling `u64` max and
  at replay ceiling 4: acquire at the ceiling is code 6, the
  generation stays at the ceiling, and the other slot still acquires.
- (Existing `projected_test.odin` already covers zero-handle Closed,
  both fault seams, and a basic lifecycle; `consumer/main.odin`
  `scene_errors` covers copied/wrong-thread handles, fail-all
  allocator rollback, reinit-stale, alias and malformed-last-item
  admission. The tests above pin the parts those do not: per-index
  allocation failure, dispatch precedence as a table, reacquire-stale,
  exact depth/buffer/submitted accounting.)

Allocation failure:

- `test_ind_allocation_failure_rollback` — a counting/failing
  `mem.Allocator` refuses the 1st, 2nd and 3rd caller allocations in
  turn (state block, reference array 0, reference array 1): each
  yields `Allocation`, a zero retryable handle (`Closed` from
  `stats`), and balanced allocs/frees; retry with the healthy
  allocator succeeds. Positive control pins that a healthy `init`
  makes exactly 3 caller-allocator allocations. Bad capacity
  (0, -3, 65537), nil renderer and nil-procedure allocator are
  rejected with zero allocator calls. Reducer-level allocation
  refusal (acquire obs 0 -> code 3 -> `Allocation`) is covered in
  `test_ind_reducer_counterexamples`. Forcing a Metal depth-texture
  allocation failure on a real device is not attempted here; that
  path is covered only at reducer level plus the consumer's
  descriptor/encoder fault seams in `projected_test.odin`.

Replay:

- In-package replay is `test_ind_directed_qnt_traces` (directed) and
  `test_ind_reducer_fuzz_invariants` (randomized, oracle-compared).
  The typed ITF replay of 100 Quint traces
  (`RAVEN_RUNNER=projected/replay`), the corrupted-trace control, and
  the Lean-vector/pixel-oracle controls in `projected/controls.py`
  are unchanged production-side evidence that only the verify gate
  executes; they are not re-implemented here.

## Reproduction (verify gate)

Run from the checkout root; the gate logs full output and exit status
per command to `.raven/projected-pass-verify.log`:

```
python3 .riela/workflows/projected-pass/verify.py
```

which runs, in order: Raven Lean prove, Quint check, package-boundary
checks, `odin test projected` and `odin run projected/consumer` under
both `-o:none` and `-o:speed` with `-vet` and
`MTL_DEBUG_LAYER=1`, 100 Quint replay traces, and
`python3 -B projected/controls.py <fresh-dir>`. The package tests must
report `Finished <N> tests ... All tests were successful.`. This file
adds 19 tests (`test_ind_checked_bytes_grid`,
`test_ind_axis_clamp_membership`, `test_ind_float_bit_classes`,
`test_ind_plane_segment_rules`, `test_ind_map_code_saturation_abi`,
`test_ind_perspective_blend_oracles`, `test_ind_reducer_exhaustive_table`,
`test_ind_reducer_counterexamples`, `test_ind_directed_qnt_traces`,
`test_ind_reducer_fuzz_invariants`, `test_ind_dispatch_precedence`,
`test_ind_allocation_failure_rollback`,
`test_ind_metal_ownership_counters`,
plus `test_ind_slice_shape_regression`,
`test_ind_alias_precedence_repeated_source`,
`test_ind_submit_after_completion`, `test_ind_wrong_thread_handle`,
`test_ind_acquire_precedence` and `test_ind_reducer_ceiling_wrap`)
on top of the 5 existing tests in
`projected/projected_test.odin`, for 24 total if all compile and run.

## Known unverified risks (for the verify step)

- Exact Odin idioms used without a compiler in this step: the
  `uintptr(rawptr(...))` ABI offset arithmetic, ternary
  `x if cond else y` in argument position, allocator-procedure
  delegation signature (copied from `consumer/main.odin`'s
  `failing_allocator`), and the exactly-3-allocations assertion in
  `test_ind_allocation_failure_rollback`. A compile error there is a
  test bug to fix in the test file, not a production finding.
- The Metal ownership test assumes `acquire` at a new extent replaces
  the cached depth (allocations 3 after 8->16->8). If the gate shows
  different counts, `design.md`'s "allocate exact extent before
  swapping" wording decides which side is wrong.
- New in this retry, also unchecked without a compiler:
  `runtime.Raw_Slice` transmutes for forged slice headers (copied from
  `atlas/review_test.odin`), `thread.create_and_start_with_data` with a
  file-level `proc(rawptr)` (copied from the fixed
  `projected/consumer/main.odin` probe), and the corrected
  `checked_axis` extremes, now restricted to the i32 clip domain plus
  `min(i64)` as the low edge. Outside that domain the subtraction in
  `checked_axis` can wrap (e.g. low `max(i64)`, high `min(i64)`); the
  design guards callers with `clip_ok` before `clamp_box`, and this
  step does not modify production, so that is recorded here rather
  than asserted either way.
- No performance claim is made anywhere in these tests.
