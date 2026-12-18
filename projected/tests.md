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
signature). The latest verify failure was different: three fault-seam
tests failed together because the seams were process-global bools stolen
across parallel test threads; production now declares them
`@(private, thread_local)`, and `test_ind_fault_thread_isolation` below
is the direct regression test for that race.

This retry adds independent coverage of the review-round production
revision (shareable-source exclusion, the three new thread-local fault
seams `fault_overlay_pass`/`fault_after_draws`/`fault_complete_error`,
the pure `target_dims_ok`/`source_dims_ok` gates, and
`issue_pass_id_from`). The verify log currently on disk
(`.raven/projected-pass-verify.log`, 37 tests, exit 0) is evidence for
the prior revision only, not for this one; `projected/projected_test.odin`
now carries 9 tests and this file adds 45 independent tests, for 54
expected in total if all compile and run. The latest failure on disk
(attempt 5) was a compile error in `projected/projected_test.odin:326`
(`&r` on a procedure parameter), since fixed by the implement step;
`test_ind_nested_proc_frame_regression` below pins that exact idiom.
The next attempt (attempt 6) instead aborted with exit -6:
`newSharedTextureWithDescriptor: Requested storage mode is not allowed
for Shared Textures`, because both shareable fixtures set `.Shared`
storage. The implement step changed both fixtures to `.Private`
(shareable backing is GPU-private); production stage 6 in
`projected/encode.odin` already rejects shareable sources via
`isShareable()` regardless of storage mode. This retry adds that
case as the named regression
`test_ind_shareable_private_storage_regression`, plus three pure
device-free tests (`test_ind_extent_code_injective_lexicographic`,
`test_ind_reducer_out_of_domain_obs`,
`test_ind_replay_poll_obs_tamper`), for 49 independent tests and 58
expected in total if all compile and run. Note that a revert to
`.Shared` storage cannot fail cleanly as a test assertion: Metal
validation aborts the whole test process (exit -6), exactly as in
attempt 6, so the regression's value is pinning the fixture shape
and the deciding rejection arm, not converting the abort.
The next attempt (attempt 7) passed everything except `controls.py`:
`.raven/projected-pass-verify.log` shows Lean prove, Quint check,
`deps.py`, 58 unit tests in both modes, the consumer in both modes
and 100 replay traces at exit 0, then `controls.py` failing at its
first Lean mutation (`lean eval failed`: the scratch copy kept the
pinned `vector_values := by decide` theorem, so the mutated vector
input made `decide` prove a false proposition and lean exited
nonzero before any comparison; the chosen mutant `bytes 1 3 3` is
also rejected as 0, not 512). The implement step fixed
`controls.py` (scratch copy omits that theorem, mutant is now
`bytes 1 2 3 -> bytes 1 1 3` requiring exactly
`LEAN_VECTOR_MISMATCH index=1 expected=384 actual=256`); that fix is
already in source and is not modified here. This retry adds the
named regression `test_ind_lean_vector_mutant_regression` plus three
pure device-free tests (`test_ind_bytes_single_field_mutants`,
`test_ind_axis_mutant_classes`, `test_ind_replay_size_pin_tamper`),
for 53 independent tests and 62 expected in total if all compile
and run. The attempt-7 log is not evidence for this revision.
The next attempt (attempt 8) failed to compile at
`projected_independent_test.odin:3167` (the unparenthesized `[?][3]i64`
literal in `test_ind_bytes_single_field_mutants`); the implement step
parenthesized it, matching the other `[?]` loops in the file, with no
assertion changed. The `.raven/projected-pass-verify.log` on disk
(attempt 8: Lean, Quint check and `deps.py` exit 0, then exit 1 at that
syntax error) is not evidence for this revision. This retry adds seven
tests (cap-equality sweep, two-axis clamp boxes, `map_code` op totality,
saturating-counter isolation, slot-swap replay commutation, discard-exit
oracle trace, destroy-on-rolled-back-handle), for 60 independent tests
and 69 expected in total if all compile and run.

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
- `test_ind_numerical_boundary_edges` — non-positive `checked_axis`
  sizes are always empty; zero-extent `clamp_box` on either axis; one-ulp
  y/z excursions and w = -0 rejected while z = -65536 and z = -0.5
  (near-plane crossings) pass; opacity exactly 0 admission-valid; the
  b-channel premultiplied counterexample (`b > a`); `map_code(3, op)` is
  `Allocation` only for op 0 and `Pending` for ops 1..6; `extent_code`
  distinctness/ordering inside the 1..8192 acquire domain.
- `test_ind_regression_numerical_edges` — negative reserved extents make
  every clip empty through `clamp_box`; signed-zero alpha premultiplied
  boundary (`0 <= -0` holds, `0.5 <= -0` rejected); subnormal, `+inf`,
  `-inf` and NaN `w` rejected through `corner_ok` itself.
- `test_ind_pass_id_monotonic_exhaustion` — two issued ids are
  consecutive above the saved counter; at `u64` max the issuer returns
  `(0, Exhausted)` and never wraps; the global counter is restored.
- `test_ind_geometry_per_index_counterexamples` — every plane corner
  index and segment endpoint index mutated in turn with NaN, subnormal,
  infinite, one-ulp-over-`|65536|`, `w = 0`, and one-ulp-outside
  `w in [1/256, 256]` values all reject, while the exact boundaries
  (`|x| = 65536`, `w = 1/256`, `w = 256`, signed zero, negative z)
  accept at every index; every UV component rejects one-ulp-over-1,
  subnormal and NaN and accepts signed zero and exactly 1; each clip
  edge one step past the i32 domain rejects in `clip_ok`, reversed-x
  and reversed-y boxes reject through `plane_ok`/`segment_ok`, and
  equal edges accept.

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
- `test_ind_replay_tamper_counterexample` — one flipped obs bit in a
  recorded 4-event trace diverges replay at exactly the mutated step
  (submit obs 0 -> Pending 3, complete then Busy, final state differs);
  the same five-cycle acquire stream replays identically under ceiling 4
  and `u64` max until the fifth acquire, where ceiling 4 is Exhausted (6)
  and the production ceiling succeeds at generation 5.
- `test_ind_replay_prefix_determinism` — 192 LCG events recorded from
  one run replayed from a fresh reducer reproduce the state at every
  step, and the state at step k equals a from-scratch run truncated at
  k (the ITF prefix property, in-package).
- `test_ind_replay_slot_op_tamper` — poll mutated to slot 1 diverges at
  the poll (Stale, slot 0 pin retained); encode mutated to submit
  (op 3) diverges at that step (Busy from Reserved, codes 0,1,1,1);
  acquire mutated to slot 1 keeps step 0's code 0 while the state
  already diverges, with codes first diverging at step 1 — a
  code-only replay would report this tamper one step late.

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
- `test_ind_preflight_stage_order` — first-failure precedence between
  every adjacent preflight stage on real Metal: Empty and Capacity
  (stage 1) beat Device (foreign renderer pointer), nil-texture scan
  beats Device, reserved-extent and raw-target-extent mismatches
  (stage 3) beat Alias, source class (no ShaderRead, stage 6) beats
  bad geometry, bad geometry beats Empty, all-clips-empty is Empty,
  a malformed last link (`r > a`) rejects the batch, and a committed
  command makes stage-2 Busy beat Alias on a second slot. Counters
  never move and the reservation stays Reserved throughout.
- `test_ind_view_alias_and_classification` — `aliases()` for a view of
  the target in both directions, sibling views of one root, an
  unrelated view, and two buffer-backed textures over one buffer
  (alias by buffer equality, class gate rejects); encode-level Alias
  for source-is-view-of-target (including clipped), sibling views,
  and target-is-view-of-source; Unsupported for an unrelated view
  source, a buffer-backed source, and Memoryless target/source
  (`storage_ok` false; Shared/Private true); a 16384-wide source at
  the exact stage-6 boundary encodes cleanly afterwards.
- `test_ind_fault_batch_atomicity` — multi-item (2 planes + 1 link)
  fault-seam encodes: `fault_begin_overlay` is Unavailable with zero
  counter movement and the slot still Reserved; `fault_after_open`
  counts the full 384-byte batch with zero draws, leaves the slot
  Discard (encode/submitted/complete/destroy all Busy) until cancel,
  and the discarded batch still marks the slot mapped-once so the
  next success is buffer reuse #1.
- `test_ind_copied_handle_after_teardown` — a copy taken while live is
  Owner for stats/cancel/encode/init/destroy after the original is
  destroyed (never reaching its freed state); the zeroed original is
  Closed and re-initable.
- `test_ind_fault_thread_isolation` — regression for the last verify
  failure: with both fault seams armed on the test thread, a spawned
  thread observes both clear, arms and clears its own without touching
  the parent's, and the parent's arms survive until the test resets them.
  Reverting the seams to process globals fails this test deterministically,
  without needing the parallel runner or a device.
- `test_ind_cross_pass_and_zero_handle` — device-free: a zero handle is
  Closed from `encode`/`submitted`/`complete` as well as `cancel`; a token
  from live Pass A presented to live Pass B (same thread) is Owner, and
  B's owner field with A's `pass_id` is Stale even at B's exact
  slot/generation; both donor and receiver slots are unaffected, and each
  token still cancels exactly once on its own Pass.
- `test_ind_acquire_extent_boundaries` — seven out-of-domain extents
  are Bad_Input with a zero token and no generation advance (first
  good acquire is gen 1); 1x1, 8192x1 and 1x8192 each allocate a
  fresh depth (allocations 3, reuses 0), and returning to 1x1
  allocates a fourth. The full 8192x8192 depth is not allocated.
- `test_ind_handle_guard_partition` — device-free guard partition on
  hand-built states: partially populated handles (self nil with
  thread/state set, self nil with only state set, self correct with
  thread zero) are Owner from both `stats` and `init`, never Closed,
  and `init` leaves them untouched; a generation from slot 1 is Stale
  on slot 0 and vice versa (slot 1 with its own generation cancels
  exactly once); token `pass_id = 0` is Stale even against a state
  whose `pass_id` is itself zero.
- `test_ind_nested_proc_frame_regression` — real Metal regression for
  the attempt-5 compile failure: a nested helper proc takes
  `r: ^m.Renderer` as a parameter and builds
  `Frame{renderer = r, ...}` directly (the `projected_test.odin:326`
  shape that failed as `&r`); bad opacity through it is Bad_Input with
  counters unchanged, good opacity encodes 128 bytes / 1 draw.
- (Existing `projected_test.odin` already covers zero-handle Closed,
  both fault seams, and a basic lifecycle; `consumer/main.odin`
  `scene_errors` covers copied/wrong-thread handles, fail-all
  allocator rollback, reinit-stale, alias and malformed-last-item
  admission. The tests above pin the parts those do not: per-index
  allocation failure, dispatch precedence as a table, reacquire-stale,
  exact depth/buffer/submitted accounting.)

Allocation failure:

- `test_ind_allocation_failure_repeated_retry` — each refused index
  (0, 1, 2) presented twice in a row on the same handle: every attempt is
  `Allocation` with an exactly zero handle, balanced allocs/frees and
  `Closed` from `stats`; a healthy init on that handle then succeeds.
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
- `test_ind_allocation_two_handle_isolation` — a live handle on a
  counting allocator (exactly 3 calls) is undisturbed while a second
  handle twice fails init at its first reference-array allocation:
  the second handle stays exactly zero and balanced after each
  refusal, the first still acquires/cancels with
  `depth_allocations == 1`, and both destroy balanced (3/3) after the
  second handle's healthy retry.

Review-round revision (independent, this retry):

- `test_ind_unsigned_dimension_oracles` — device-free grid for
  `target_dims_ok`/`source_dims_ok` over 13 raw `u64` edges (0, 1, 8192/
  8193, 16384/16385, `max(int)`, `max(int)+1`, `max(u64)`) against a
  u64-only oracle, plus `checked_axis` at the i64 extremes
  (`max,min` -> 0, `min,max` -> size, size `max(i64)`).
- `test_ind_new_fault_seam_thread_isolation` — spawned-thread probe for
  the three new seams, mirroring `test_ind_fault_thread_isolation`:
  child starts clear, arms/clears its own, parent arm untouched.
- `test_ind_fault_overlay_pass_consumption` — real Metal: preflight
  failure and wrong-phase Busy do not consume the seam; with both
  descriptor seams armed, `fault_overlay_pass` fires first and
  `fault_begin_overlay` survives to the next encode on the same token;
  the failed attempts count nothing and do not mark the slot mapped-once
  (first later success has `buffer_reuses == 0`).
- `test_ind_fault_after_draws_boundaries` — real Metal: fault=2 fires on
  the link draw across the plane/link seam (both draws + full batch
  counted, pins held, Discard); a clipped-off first plane issues no draw
  so fault=1 fires after the first visible plane; arms 99/-1/0 never
  fire, encode succeeds, and the arm stays set (reset explicitly).
- `test_ind_complete_error_seam_consumption` — real Metal: Stale and
  wrong-phase Busy polls leave `fault_complete_error` armed; the first
  eligible `complete()` is `GPU_Error` with `terminal_failures` +1 and
  `submitted_current` -1 exactly once, the other slot completes for
  real, and re-arming fires again (`terminal_failures == 2`).
- `test_ind_shareable_precedence` — real Metal: a shareable source with
  nil IOSurface is `Unsupported` (only the `isShareable()` arm can
  reject it), shareable beats bad geometry and the Empty decision, and
  a shareable second plane rejects the batch with counters unchanged
  and the reservation intact.
- `test_ind_init_precedence_and_capacity_one` — nil Pass is Owner;
  nil renderer is Bad_Input and a zero renderer is Device, both before
  Capacity and with zero allocator calls; capacity 1 inits with exactly
  3 allocator calls (balanced after destroy), encodes one record, and
  rejects two records as Capacity with zero counter movement.
- `test_ind_replay_token_extent_tamper` — in-package replay
  counterexamples: a mutated poll token diverges at the poll (Stale,
  pin held); a mutated acquire extent keeps every code identical but
  lands in a different final state, so code-only replay would miss it.
- Heap-backed and framebuffer-only source creation are not exercised:
  no in-repo creation idiom exists to copy without a compiler this
  step, so those stage 5/6 arms remain covered only by
  `common_class_ok`/`isFramebufferOnly()` reading in production plus
  the buffer-backed/view cases above. Forcing `make_depth` failure at
  acquire (the `Allocation` arm of `acquire`) likewise has no seam and
  is not attempted; reducer-level obs-0 refusal covers the mapping.

Attempt-6 regression and pure counterexamples (independent, this retry):

- `test_ind_shareable_private_storage_regression` — real Metal
  regression for the attempt-6 exit -6 abort: the shareable fixture is
  created with `.Private` storage (the fix's exact shape), creation
  succeeds, `isShareable()` holds with a nil IOSurface and
  `storage_ok()` true, so the stage-6 `Unsupported` rejection is
  decided by the shareable arm alone; counters are unchanged, the
  reservation stays Reserved (reacquire is Busy), and a good plane
  still encodes and cancels on the same token.
- `test_ind_extent_code_injective_lexicographic` — device-free:
  `extent_code(x, y) = x * 16384 + y` over the boundary extents
  {1, 8191, 8192} x {1, 8192} is pairwise injective and x-dominant
  ({8192,1} exceeds {8191,8192}), so the reducer's (gen, extent) pin
  ledger can never conflate two extents; the largest code
  (8192*16384+8192) is carried intact from acquire through
  encode/submit into `pins[0]`.
- `test_ind_reducer_out_of_domain_obs` — device-free totality grid:
  obs in {-2, -1, 0, 1, 2, 3, 99} x every phase x op 0..6 x token
  {0,1,2,3}, field-compared against the Quint-transcribed oracle.
  Pins the out-of-contract behaviour (nonzero obs is success evidence
  for ops 0/2/3; for poll only obs 2 is terminal error, obs 3/-1
  complete) with named cases, recording that production callers emit
  only obs 0/1/2, so any future obs guard is a deliberate change.
- `test_ind_replay_poll_obs_tamper` — device-free replay
  counterexample: mutating a recorded poll obs 1 -> 2 diverges the
  codes at exactly the poll step ([0,0,0,5,0] vs [0,0,0,0,0]) yet the
  tampered and original runs converge to the identical final state
  after the next acquire, so per-step codes -- not final state alone
  -- are the replay evidence; the complementary 1 -> 0 mutation
  ([0,0,0,3,1]) leaves the slot Submitted with its pin held.

Attempt-7 regression and mutant tables (independent, this retry):

- `test_ind_lean_vector_mutant_regression` — regression for the
  attempt-7 `controls.py` failure (see Status): production
  `checked_bytes(1, 2, 3) == 384` (vector index 1),
  `checked_bytes(1, 1, 3) == 256` (the fixed mutant,
  `128 * (1 + 1)`, i.e. the `actual=256` in the exact
  `LEAN_VECTOR_MISMATCH index=1 expected=384 actual=256`
  discrepancy) and `checked_bytes(1, 3, 3) == 0` (the old mutant:
  total 4 exceeds cap 3, so it rejects rather than yielding 512),
  with the independent `ind_bytes` oracle agreeing on all three.
- `test_ind_bytes_single_field_mutants` — every single-field mutant
  of `bytes(1, 2, 3)`: `p+1`/`c+1` reject to 0 across the cap
  boundary, `p-1`/`c-1` give 256, `c` to zero gives 128, `cap+1`
  and `cap` to 65536 are invisible (384 unchanged, total still
  fits), `cap-1` rejects to 0; oracle agreement looped over the
  table. Pins which fields a useful targeted mutation may touch.
- `test_ind_axis_mutant_classes` — `checked_axis` mutant classes
  against `max(0, min(b, size) - max(a, 0))`: left-edge mutants at
  or below zero are indistinguishable (`(-2,3,10)`, `(0,3,10)`,
  `(-9,3,10)` all 3), an inside left mutant shortens (2), right
  and size mutants change the length (4, 2), fully-offscreen and
  reversed boxes are exactly 0, zero size is empty.
- `test_ind_replay_size_pin_tamper` — acquire size 1 -> 2 leaves
  every per-step code identical through encode/submit/poll, but
  the Submitted pin carries `{gen 1, extent 2}` instead of
  `{gen 1, extent 1}` and the retired slot keeps extent 2, so only
  a state/pin-comparing replay catches this tamper class.

Attempt-8 regression follow-up and boundary tables (independent, this retry):

- `test_ind_bytes_cap_equality_sweep` — device-free: for every total
  1..64 at splits {0, total/2, total}, `cap == total` admits exactly
  `128 * total` bytes, `cap - 1` rejects to 0, and `cap + 1` is
  indistinguishable; oracle (`ind_bytes`) agreement per case. The
  65536-record ceiling fills exactly 8388608 bytes at splits
  half/half, all-planes and all-links, and one record over rejects.
- `test_ind_clamp_box_two_axis_partial` — device-free: both axes partial
  at once (the membership test proves one axis with the other full),
  checking the exact returned box for independent left/top/right/bottom
  clamps, one-pixel slivers at all four corners, exact-fit identity,
  and emptiness for edge-touching, fully-offscreen, zero-width/height
  and reversed boxes.
- `test_ind_map_code_op_totality` — device-free counterexample table:
  code 3 maps to `Allocation` only for op 0 and `Pending` for ops
  -2,-1,1..7,99; unknown codes (-100,-1,8,9,99) map to `Busy` for
  every op in that set.
- `test_ind_sat_add_counter_isolation` — device-free ownership
  counters: exact fill at `u64` max is not overflow, the next unit
  saturates sticky there, the sibling counter's value is untouched,
  a zero delta at max on a fresh state is not overflow, and a 512-step
  LCG walk over two counters matches a saturating oracle step for
  step including the overflow flag and the saturation step.
- `test_ind_replay_slot_swap_commutation` — device-free replay:
  swapping acquire/encode/submit order across slots 0 and 1 (extents
  1 and 2) yields identical codes, final state and pins
  ({1,1},{1,2}); swapping a same-slot encode before its acquire
  diverges at step 0 (Stale 2), the following submit is Busy (1) from
  Reserved with no pin held, and the final state differs.
- `test_ind_replay_discard_exit_trace` — device-free replay, field-
  compared against `ind_apply` at every step: acquire, op-5 partial
  to Discard (code 4), destroy Busy (1), obs-0 cancel Pending (3) with
  Discard preserved, obs-1 cancel exits to Idle retaining gen/extent,
  destroy closes (0) with both slots empty.
- `test_ind_allocation_destroy_on_zero` — real Metal, reusing the
  rollback allocator idiom: after init is refused at allocation index
  0, 1 or 2, the handle is exactly zero, `destroy` and `stats` both
  report `Closed` (destroy follows `check_handle`, never freeing the
  nil state), memory stays balanced, and a healthy init/destroy then
  succeeds on the same handle.

Replay:

- In-package replay is `test_ind_directed_qnt_traces` (directed),
  `test_ind_reducer_fuzz_invariants` (randomized, oracle-compared) and
  `test_ind_replay_prefix_determinism` (recorded-event prefix replay).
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
adds 32 tests (`test_ind_checked_bytes_grid`,
`test_ind_axis_clamp_membership`, `test_ind_float_bit_classes`,
`test_ind_plane_segment_rules`, `test_ind_map_code_saturation_abi`,
`test_ind_perspective_blend_oracles`, `test_ind_reducer_exhaustive_table`,
`test_ind_reducer_counterexamples`, `test_ind_directed_qnt_traces`,
`test_ind_reducer_fuzz_invariants`, `test_ind_dispatch_precedence`,
`test_ind_allocation_failure_rollback`,
`test_ind_fault_thread_isolation`,
`test_ind_cross_pass_and_zero_handle`,
`test_ind_allocation_failure_repeated_retry`,
`test_ind_regression_numerical_edges`,
`test_ind_replay_tamper_counterexample`,
`test_ind_metal_ownership_counters`,
plus `test_ind_slice_shape_regression`,
`test_ind_alias_precedence_repeated_source`,
`test_ind_submit_after_completion`, `test_ind_wrong_thread_handle`,
`test_ind_acquire_precedence`, `test_ind_reducer_ceiling_wrap`,
`test_ind_numerical_boundary_edges`,
`test_ind_pass_id_monotonic_exhaustion`,
`test_ind_replay_prefix_determinism`, `test_ind_preflight_stage_order`,
`test_ind_view_alias_and_classification`,
`test_ind_fault_batch_atomicity`,
`test_ind_copied_handle_after_teardown` and
`test_ind_acquire_extent_boundaries`)
plus this retry's 8 (`test_ind_unsigned_dimension_oracles`,
`test_ind_new_fault_seam_thread_isolation`,
`test_ind_fault_overlay_pass_consumption`,
`test_ind_fault_after_draws_boundaries`,
`test_ind_complete_error_seam_consumption`,
`test_ind_shareable_precedence`,
`test_ind_init_precedence_and_capacity_one`,
`test_ind_replay_token_extent_tamper`)
plus this retry's 5 (`test_ind_geometry_per_index_counterexamples`,
`test_ind_handle_guard_partition`, `test_ind_replay_slot_op_tamper`,
`test_ind_nested_proc_frame_regression`,
`test_ind_allocation_two_handle_isolation`)
plus this retry's 4 (`test_ind_shareable_private_storage_regression`,
`test_ind_extent_code_injective_lexicographic`,
`test_ind_reducer_out_of_domain_obs`,
`test_ind_replay_poll_obs_tamper`)
plus this retry's 4 (`test_ind_lean_vector_mutant_regression`,
`test_ind_bytes_single_field_mutants`,
`test_ind_axis_mutant_classes`,
`test_ind_replay_size_pin_tamper`)
plus this retry's 7 (`test_ind_bytes_cap_equality_sweep`,
`test_ind_clamp_box_two_axis_partial`,
`test_ind_map_code_op_totality`,
`test_ind_sat_add_counter_isolation`,
`test_ind_replay_slot_swap_commutation`,
`test_ind_replay_discard_exit_trace`,
`test_ind_allocation_destroy_on_zero`)
on top of the 9 tests now in
`projected/projected_test.odin`, for 69 total if all compile and run.

- New in this retry, also unchecked without a compiler:
  `test_ind_view_alias_and_classification` relies on
  `rootResource()` of sibling views sharing the base texture (the
  design's sibling-alias requirement); if the gate shows Unsupported
  instead of Alias for the sibling encode, that is a production
  predicate finding, not a test fix. Memoryless texture creation and
  the 16384-wide source follow atlas/review_test.odin precedent.
  `test_ind_pass_id_monotonic_exhaustion` now exercises a test-local
  counter through `issue_pass_id_from` and asserts only `b > a` for the
  locked global issuer, so it is safe under the parallel runner.
  `test_ind_preflight_stage_order` relies on a committed command
  reporting a non-NotEnqueued status in stage 2. The buffer-backed
  textures in the view test are released at the end of the test body;
  an early return on the Memoryless creation check would leak them in
  an already-failing test.
- The last verify log (`.raven/projected-pass-verify.log`) failed at
  the `deps.py projected/consumer` build on the production `NS.AT`
  constant-string error; that is a production compile regression the
  gate's dependency build catches before any test runs, and the
  implement step has since fixed it in `projected.odin`. No unit test
  here can regress that class; the slice-shape and wrong-thread tests
  above remain the test-side regression coverage for the earlier
  malformed-slice and thread-signature failures.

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
- New in this retry, also unchecked without a compiler:
  `test_ind_complete_error_seam_consumption` expects `submitted` on a
  just-committed command to observe Committed evidence (the
  `retire_cmd` precedent), and its first `GPU_Error` poll relies on the
  seam preempting whatever the real command status is by then.
  `test_ind_shareable_precedence` relies on `test_plane(shared)`
  accepting the `newSharedTextureWithDescriptor` result exactly as
  `projected_test.odin`'s `try_reject` does, and on `cancel` releasing
  an unsubmitted Encoded reservation (the fault-batch precedent).
  `test_ind_fault_after_draws_boundaries` pins that an arm which never
  equals the issued count stays armed; if the gate shows production
  clearing it on success instead, that is a production finding, and
  each arm is reset in-test regardless so no later case is poisoned.
- New in this retry, also unchecked without a compiler:
  `test_ind_fault_thread_isolation` assumes a spawned `core:thread`
  starts with zeroed thread-local storage for the fault seams — the same
  assumption the production fix relies on under the parallel runner.
  `test_ind_cross_pass_and_zero_handle` and
  `test_ind_replay_tamper_counterexample` are device-free; the repeated
  allocation-retry test needs a Metal renderer like the existing
  allocation test. No performance claim is made anywhere in these tests.
- This retry's five tests are likewise unchecked without a compiler:
  `test_ind_nested_proc_frame_regression` copies the fixed
  `try_reject` nested-proc shape from `projected/projected_test.odin`
  (parameter `r` passed directly into `Frame`), so if the gate shows
  a compile error there it is a test idiom bug, not a production
  finding. `test_ind_handle_guard_partition` assumes the test
  thread's id is nonzero only inside its own `if thread_id() != 0`
  gate. Heap-backed and framebuffer-only source creation remain
  unexercised: this step searched the checkout for a creation idiom
  and found none to copy, so those stage 5/6 arms stay covered only
  by the buffer-backed/view/shareable cases above.
- This retry's four tests are likewise unchecked without a compiler:
  `test_ind_shareable_private_storage_regression` copies the fixed
  `.Private` shareable fixture verbatim from
  `test_ind_shareable_precedence` (plus a `storage_ok(shared)` call,
  whose selector production already uses), so a compile error there
  is a test idiom bug, not a production finding -- while a revert to
  `.Shared` storage would abort the process at exit -6 as in
  attempt 6, before any assertion could report. The three pure
  tests reuse only `lt.apply`/`extent_code` and the existing oracle
  helpers; `test_ind_reducer_out_of_domain_obs` deliberately pins
  the reducer's total behaviour outside the Quint obs domain, so if
  the gate disagrees, the oracle transcription and production agree
  with each other and the disagreement is against the pinned
  expectation recorded here, to be resolved by amending this test
  only with a matching production decision.
- This retry's four tests are likewise unchecked without a compiler:
  they are device-free and reuse only `checked_bytes`/`checked_axis`/
  `ind_bytes`/`lt.apply` idioms already proven by the 58 passing tests
  in the attempt-7 log. They pin the exact mutant values the fixed
  `controls.py` asserts (`384`/`256`/`0`); the `controls.py` scratch
  Lean mutation itself (omitted `vector_values` theorem, exit-0
  `#eval`) remains gate evidence, not re-implemented here. Heap-backed
  and framebuffer-only source creation remain unexercised for the
  reason recorded above: no in-repo creation idiom exists to copy
  without a compiler this step.
- This retry's seven tests are likewise unchecked without a compiler
  in this step. Six are device-free and reuse only idioms proven by
  the passing tests (parenthesized `[?]` loop literal as at the fixed
  line 3167, named-field `gpu.Pixel_Box` literals, the line-371
  ternary in `expect_value` argument position, `lt.apply`/`ind_apply`
  field comparison, `[N]lt.Event` trace arrays, `sat_add`/`State`
  counter access). The seventh,
  `test_ind_allocation_destroy_on_zero`, copies the allocation-rollback
  test's renderer/allocator setup verbatim and adds only
  `destroy(&p) == .Closed` on the zeroed handle, which follows the
  `check_handle` zero branch read in `projected/projected.odin`. A
  compile error in any of these is a test idiom bug, not a production
  finding.
