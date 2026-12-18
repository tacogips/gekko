# Tests: composited window backgrounds

Only the verify step runs tests (`.riela/workflows/window-backdrop/verify.py`);
this file describes what each layer covers. No result is asserted here.

## Portable package (`window/backdrop/backdrop_test.odin`, `#+test`)

- `resolve_table`: all eleven request/capability/titlebar rows plus the
  exhaustive 3×2×2 cross-check against `resolve_surface`, the blur
  iff-condition, and chrome suppression on fallback.
- `refresh_is_sticky`: downgrade to opaque/reduced, stickiness across
  repeat and cleared settings, solid unchanged, resolve-then-refresh
  always solid.
- `setup_plans_and_snapshot`: token plans [1,2,7], [1,2,3,6,7],
  [1,2,3,4,5,6,7], release-token mirroring, out-of-plan rejection, and
  the publication gate (full prefix + delegates complete only; tracking
  failure and partial prefixes return the invalid zero value).
- `visibility_edges`: seeded/unseeded rising and falling transitions.
- `arithmetic_bounds_and_bytes`: exact dyadic endpoints, half-up oracle
  (1/2 → 128), numerator bounds over the full bounded grid, and rejection
  outside `d ≤ 256` / inputs above `d`.
- `color_admission`: finite [0,1] f32 acceptance including signed zero;
  NaN/infinity/out-of-range rejection.
- `surface_validity`: unknown surface codes rejected.

## Independent portable tests (`window/backdrop/backdrop_independent_test.odin`, `#+test`)

Oracles are re-derived rather than copied from the production
expressions: alpha/channel numerators use the rearranged fraction
forms `a*d + b*d - a*b` and `c*a*d + k*b*d - k*b*a` in `u128`, and the
byte oracle is checked through its nearest-integer characterization
(ties upward) as well as exact tie cases.

- `independent_blend_oracle_exhaustive_small`: every `d` in 1..8 with
  all `c,a,k,b` in `0..d` against the `u128` oracle, endpoint identities
  (opaque foreground, clear-through), Lean-style numerator bounds,
  clear-byte agreement, and alpha monotonicity in `a` and `b`.
- `independent_blend_oracle_sampled_wide`: 4000 deterministic-LCG
  samples over the full `d ≤ 256` domain against the same oracle and
  byte characterization.
- `byte_oracle_ties_and_bounds`: endpoints for every denominator, exact
  halves rounding up, the unbounded-as-a-function case, and the
  degenerate zero denominator.
- `blend_rejection_counterexamples`: each input individually above `d`
  (including source alpha) rejected with zeroed outputs; denominators
  0, 257 and huge rejected.
- `color_admission_counterexamples`: NaN/±infinity/above-1/below-0 in
  every component position; signed zero accepted everywhere.
- `resolve_precedence_counterexamples`: solid ignoring the reduced
  setting, reduced winning over unsupported, transparent ignoring
  material support, and the full `chrome` cross-product.
- `refresh_counterexamples`: unpublished candidates stay invalid, a
  solid fallback keeps its original reason and chrome, and stickiness
  holds for every surface/validity pair.
- `snapshot_gate_counterexamples`: wrong, negative, oversized and
  cross-plan held counts never publish; the gate inspects only held
  count and delegates completion; `published` agrees with `snapshot`
  over the whole grid.
- `visibility_unseeded_counterexamples`: unseeded samples where the
  previous bit is true.
- `ownership_prefix_unwind_and_reuse`: numeric Quint token values,
  every setup prefix unwinding deep-first with each token once, a
  repeat unwind emitting nothing, and the next plan reusing the emptied
  stack (the Lean `balanced`/`onceOnly`/`repeatClose`/`reuse` shapes).
- `quint_open_encoding_replay`: all 24 Quint `open` arguments decoded
  from `appearance.qnt` (reason/plan/chrome formulas and the
  `total`/`token` take/drop encodings) against the production
  decisions.

## Counterexample portable tests (`window/backdrop/backdrop_counterexample_test.odin`, `#+test`)

- `brute_nearest_byte_oracle_exhaustive`: `byte_round` against a
  brute-force nearest-integer search (ties to the larger quotient) for
  every denominator 1..256 with all numerators up to the denominator,
  numerators up to twice the denominator for small denominators, and
  the largest blend denominators (`256^2`, `256^3`) at endpoints.
- `max_denominator_alpha_exhaustive`: every (a, b) at d = 256 against
  the u128 alpha oracle, alpha bounded by d² and non-decreasing in
  each argument; channel extremes (`c`, `k` in {0,1,255,256}) over a
  coarse grid against the channel oracle and channel ≤ alpha·d.
- `premul_clear_exhaustive_bounds`: every (k, b) at d = 256 — premul
  exact in u128, clear bytes matching the oracle and monotone in k,
  and the opaque-channel/alpha reductions to `byte_round(·, 256)`.
- `transparent_and_opaque_source_identities`: a transparent source
  reproduces the clear byte (exact for even d, within one code for
  odd d, where the scaled rounding term differs); an opaque source
  has alpha byte 255 and a destination-independent channel byte.
- `color_boundary_bit_patterns`: f32 bit patterns just above 1, the
  largest below-one value, least positive/negative subnormals, and
  negative/payload NaNs, in every component position.
- `invalid_surface_defaults_and_appearance_same`: all 253 unknown
  surface codes invalid and resolving solid/unsupported with the
  defensive default plan (the session rejects them earlier via
  `config_valid`); `appearance_same` flips on each single field.
- `quint_directed_open_scenarios`: the five directed Quint runs
  (`effectFailureTest`, `attachmentFailureTest`, `deniedTest`,
  `trackingFailureTest`, `nativeTest`) decoded from their open
  arguments, including first-drop tokens 3, 6 and 5 after prefix
  failures and plan retention across the native-test reduce.

## Gap-closing portable tests (`window/backdrop/backdrop_gap_test.odin`, `#+test`)

- `gap_channel_monotone_and_oracle`: every (c, a, k, b) for d in 1..16
  against the split-product u128 channel oracle
  `k*b*(d-a) + c*a*d`; channel numerators bounded by alpha·d and
  non-decreasing in the source channel c and clear channel k in both
  directions.
- `gap_byte_ties_large_denominators`: byte oracle at every d² and d³
  denominator for d in 1..256 at {0, 1, den/2, den-1, den}, checked
  through the nearest-integer characterization (ties upward), with
  explicit even-denominator 127.5 → 128 and quarter-denominator
  63.75 → 64 ties.
- `gap_color_subnormal_boundaries`: largest subnormal, smallest
  normal and negative zero accepted in every component position;
  negative subnormal/normal boundaries rejected.
- `gap_refresh_unknown_surface`: an unknown surface code downgrades
  under reduced transparency and is unchanged otherwise (the session
  layer rejects such codes earlier via `config_valid`).
- `gap_quint_directed_full_sequences`: all five directed Quint runs
  driven through the production decisions only — complete take fx and
  drop fx (10 + token, deep first) sequences, close accounting, the
  fx-8 reduce keeping the blurred plan, token-7-held tracking failure
  never publishing, and commit surviving a later failure.

## Window package (`window/backdrop_window_test.odin`, `#+test`)

Fake-backend sessions drive the production session code:

- Unknown surface is `Bad_Config` before any acquisition; nil window
  snapshots are invalid.
- Publication modes: opaque zero config, transparent and blurred publish
  matching snapshots visible in draw and close hooks; reduced-transparency
  and unsupported-material requests publish opaque fallbacks with the
  right reason and chrome off.
- Tracking failure (fake `.Delegates` fails after the content edge):
  `.Delegate` failure, no init, invalid live and result snapshots,
  exactly one native close, no close hook.
- A later `.Timer` failure keeps the committed `Result.appearance` while
  the live snapshot clears after cleanup.
- Downgrade clean: one display request, sticky afterwards, unchanged
  samples add nothing. Downgrade, layer replacement and visibility rising
  while `frame_deferral == .Waiting`: `dirty` only, `.Waiting` preserved,
  `deferred_display` clear, no display call; an explicit wake displays
  once under the existing rules.
- Visibility: seed at front, duplicate/falling samples coalesce, rising
  edge marks metrics stale once.
- Alpha/IME class: for a `.Text_Client` base whose installer is the real
  `ime.install`, the alpha subclass has the base as superclass, the exact
  instance class is the subclass, `NSTextInputClient` is adopted directly
  and conformed to, `acceptsFirstResponder`/`keyDown:` implementations are
  identical to the base's, `isOpaque` is false, and
  `ime.attach`/`bound_session`/`detach` round-trips through the inherited
  session ivar. A `.Normal` base fails `.Text_Client` alpha construction
  with the pair disposed and unregistered; in `.Normal` mode the alpha
  subclass builds and caches. Fake-backend sessions must simulate
  installation explicitly (the fake publishes in its `.Delegates`
  acquisition); they never imply native publication.

Existing window, resident, backpressure and corrective suites are
unchanged and must keep passing.

## Independent window tests (`window/backdrop_independent_window_test.odin`, `#+test`)

- `backdrop_allocation_failure_every_slot_balanced`: acquisition
  failure injected at each of the five slots for a blurred request —
  the mapped `Failure` kind, the acquired prefix, publication only
  after `.Delegates` (so a `.Timer` failure retains the last snapshot),
  balanced reverse-order release with no double release, exactly one
  native close when `.View` was held and none otherwise, and repeated
  cleanup emitting nothing further.
- `backdrop_preflight_failure_acquires_nothing`: a preflight failure
  acquires, closes and releases nothing.
- `backdrop_window_reuse_after_downgrade_and_tracking_failure`: the same
  `Window` storage after a live downgrade reopens solid with a fresh
  token plan (no sticky or plan leakage), and after a tracking failure
  opens cleanly once the fault clears.
- `backdrop_unpublished_refresh_and_layer_are_noops`: before
  publication, refresh, layer replacement and a rising visibility
  sample change no snapshot, mark nothing stale and request no display;
  the same refresh applies once publication completes.
- `backdrop_solid_chrome_survives_reduced_sample`: a solid window with
  a transparent titlebar is bit-identical after reduced-transparency
  sampling, with no display request.
- `backdrop_fallback_candidate_never_publishes_early`: reduced and
  unsupported fallback candidates stay private through a tracking
  failure; neither snapshot publishes.

## Counterexample window tests (`window/backdrop_counterexample_window_test.odin`, `#+test`)

- `backdrop_allocation_failure_transmitting_plans_balanced`: the
  opaque and transparent plans under acquisition failure at each of
  the five slots — mapped failure, acquired prefix, recorded token
  stack once `.View` is held, publication only after `.Delegates`,
  reverse-order release from the ledger, native-close count, and
  repeated cleanup emitting no further ledger entries.
- `backdrop_preflight_every_failure_kind_acquires_nothing`: every
  non-`None` `Failure` kind from preflight is recorded verbatim with
  nothing acquired, closed or released, and an invalid result
  appearance.
- `backdrop_token_plans_and_fallback_plans_recorded`: for sampled
  capability pairs, the candidate surface, published snapshot and
  recorded token stack per plan — initial fallbacks record the solid
  plan, transparent ignores material support, opaque ignores reduced
  transparency.
- `backdrop_live_downgrade_keeps_token_plan`: transparent and blurred
  downgrades publish solid/reduced while the original plan surface
  and token stack stay byte-identical until cleanup, and stay sticky
  after the setting clears.
- `backdrop_reuse_cycle_token_counts`: one `Window` through
  opaque → transparent → blurred → opaque → transparent lives, each
  with a fresh snapshot and exact 3/5/7/3/5-token stack, drained to
  zero at every close.
- `backdrop_fallback_timer_failure_retains_fallback_snapshot`: a
  reduced-transparency blurred request failing at `.Timer` retains
  the committed solid fallback snapshot and its three-token plan.

## Gap-closing window tests (`window/backdrop_gap_window_test.odin`, `#+test`)

- `backdrop_front_failure_retains_committed_snapshot`: fronting
  failure after a successful init keeps the committed snapshot in
  the live view and in `Result.appearance`, drains all tokens, and
  closes natively exactly once.
- `backdrop_init_rejection_retains_committed_snapshot`: a rejecting
  init hook still counts as entered, so the close hook runs once
  seeing the committed transparent snapshot, and the result retains
  it under `.Init_Rejected`.
- `backdrop_tracking_failure_opaque_and_transparent_plans`: tracking
  failure on the 3- and 5-token plans holds the full prefix, never
  publishes, closes natively once, runs no close hook, and leaves an
  invalid result.
- `backdrop_view_failure_fallback_candidate_acquires_nothing`: a
  `.View` allocation failure for a reduced-transparency blurred
  request resolves and publishes no candidate, releases only the
  Renderer/Block prefix, and closes nothing.
- `backdrop_repeated_cleanup_after_success_emits_nothing`: repeated
  cleanup/finish after a successful blurred close adds no ledger
  entries, releases or closes, and the result snapshot survives.

## Regression portable tests (`window/backdrop/backdrop_regression_test.odin`, `#+test`)

- `regression_transparent_opaque_identities_d16_exhaustive`: the d=16
  verify failure (fixed 8-slot sample array overflowed) as a direct
  regression — every d in 1..20 with all (c, k, b) iterated without
  fixed-size storage; transparent-source clear equality (even d) or
  within-one-code (odd d), opaque-source alpha 255 and channel bytes
  against the brute-force nearest search, plus the wide denominators.
- `regression_premul_clear_d255_exhaustive`: every (k, b) at the
  largest odd denominator 255 — premul/clear oracles, nearest-tie
  characterization, and monotonicity.
- `regression_channel_monotone_in_b_and_endpoints`: channel
  non-decreasing in clear alpha b and exact endpoint reductions
  (a=d, a=0, c=k=0) for d in 1..12.
- `regression_byte_above_range_large_denominators`: byte oracle above
  the byte range at d²/d³ for d in {200, 255, 256} against the
  brute-force search and the nearest characterization.
- `regression_token_values_and_far_out_of_range`: Quint token values
  1–7 and far out-of-range setup/release indices on every plan;
  unknown surfaces yield no token at any position.
- `regression_resolve_unknown_surface_first_match`: portable
  first-match behaviour for an unknown surface code (the session
  rejects such codes earlier via `config_valid`), contrasted with
  the `resolve_surface` defensive default.

## Regression window tests (`window/backdrop_regression_window_test.odin`, `#+test`)

- `backdrop_fallback_allocation_failure_every_slot_balanced`:
  acquisition failure at each slot for both initial-fallback reasons
  (reduced transparency, unsupported material) — solid plan tokens,
  publication only after `.Delegates`, balanced reverse release,
  native-close counts, and repeated cleanup emitting nothing.
- `backdrop_publish_gate_direct_and_nil_helpers`: failed publication
  gates (short/empty/overlong prefix, incomplete delegates) leave
  both snapshots untouched; a passing gate moves both together; nil
  window snapshot/refresh/layer/visibility helpers are no-ops.
- `backdrop_unseeded_visibility_at_window_level`: an unseeded sampler
  with a stale cached bit seeds without scheduling, then coalesces
  duplicates and marks metrics stale once on the seeded rising edge.
- `backdrop_native_close_retains_result_appearance`: duplicate native
  closes stop once, the close hook and result keep the verified
  snapshot, no explicit native close is emitted, and cleanup clears
  only the live snapshot.

## Audit portable tests (`window/backdrop/backdrop_audit_test.odin`, `#+test`)

- `audit_channel_direction_in_source_alpha`: channel numerators are
  not monotone in source alpha — exhaustive sign check for d ≤ 12
  (rises iff `c*d > k*b`, falls iff `c*d < k*b`, equal iff equal),
  including the decreasing counterexample where the clear channel
  is brighter than the source channel.
- `audit_clear_byte_monotone_in_clear_alpha`: clear bytes are
  non-decreasing in clear alpha b for d ≤ 32, a translucent clear
  never exceeds the opaque clear of the same channel, and
  `premul(k, b)` stays within each factor times d.
- `audit_double_blend_associates`: two source-over blends associate
  exactly at the numerator level — src1 over (src2 over clear)
  equals (src1 over src2) over clear over d³ (alpha) and d⁴
  (premultiplied channel) in u128, exhaustive for d ≤ 6, with the
  composed channel bounded by the composed alpha.
- `audit_plan_growth_and_endpoints`: ownership plans grow by exact
  token sets (transparent adds {3, 6}, blurred adds {4, 5}), each
  plan starts at token 1, ends at token 7, and uses each token once.
- `audit_chrome_and_refresh_counterexamples`: an unknown fallback
  code suppresses chrome; a transmitting candidate with a stale
  reason keeps it when not reduced and has it overwritten by the
  reduced reason (validity preserved) when reduced; the zero
  appearance is unchanged by refresh.
- `audit_denominator_one_exhaustive`: all 16 bit combinations at
  d = 1 against the u128 oracles, input 2 rejected, denominator
  boundary and huge-denominator rejection.
- `audit_replay_all_open_prefix_failures`: every Quint open
  argument 0..23 at every take prefix (empty through full) through
  the production decisions — publication iff the prefix is full,
  deep-first 10+token unwind with each token once, no take past a
  full plan, no drop past a drain, and reopening the same argument
  after a balanced drain reproduces the identical candidate/plan.

## Audit window tests (`window/backdrop_audit_window_test.odin`, `#+test`)

- `backdrop_audit_front_failure_every_surface_and_reopen`: front
  failure on opaque, transparent and blurred keeps the committed
  snapshot and token plan, closes natively once, retains the
  snapshot in the result, and the same `Window` storage reopens
  cleanly (fresh snapshot, exact token count) once fronting works.
- `backdrop_audit_init_rejection_every_surface`: a rejecting init
  hook on every surface still counts as entered, so the close hook
  runs once seeing the committed snapshot and the result retains
  it under `.Init_Rejected`.
- `backdrop_audit_native_close_every_plan`: duplicate native
  closes on all three plans latch the stop gate once (no loop
  stop counted without a loop), keep the live snapshot until
  cleanup, run the close hook once, emit no explicit native
  close, and retain the snapshot in the result.
- `backdrop_audit_transparent_fallback_allocation_failure_every_slot`:
  a transparent request under reduced transparency uses the solid
  plan; failure at each of the five slots releases exactly the
  acquired prefix in reverse order, publishes only after
  `.Delegates` (retaining the reduced fallback at `.Timer`), and
  repeated cleanup emits nothing.
- `backdrop_audit_tracking_failure_transparent_fallback_private`:
  the transparent-requested reduced fallback candidate stays
  private (solid plan recorded, neither snapshot published) when
  tracking fails, with exactly one native close and no close hook.
- `backdrop_audit_successful_close_release_order`: a successful
  blurred close releases Timer, Delegates, View, Block, Renderer
  in that order with the token stack drained and no double release.
- `backdrop_audit_falling_visibility_while_waiting_silent`: falling
  and duplicate-falling samples while `frame_deferral == .Waiting`
  update only the cached bit (no dirty, no stale marking, no
  display request); the following rising edge marks stale and
  dirty while preserving `.Waiting`.

## Final portable tests (`window/backdrop/backdrop_final_test.odin`, `#+test`)

- `final_alpha_symmetry_and_complement`: `over_alpha` is symmetric in
  source/clear alpha and partitions d² with its complement
  `(d-a)*(d-b)` — exhaustive for d ≤ 16 plus wide LCG samples.
- `final_premul_algebra`: premultiply commutes, annihilates at zero,
  is the identity at d, and steps by k per clear-alpha increment.
- `final_channel_byte_not_above_alpha_byte`: the byte-level consequence
  of channel ≤ alpha·d — channel byte never exceeds alpha byte,
  exhaustive for d ≤ 8 and on the {0,1,127,128,255,256} grid at d=256.
- `final_refresh_grid_idempotent_and_validity_preserving`: every
  valid/surface/titlebar/fallback combination — not-reduced is the
  identity, reduced downgrade preserves validity (including an
  invalid candidate), and the result is a fixed point of both settings.
- `final_blend_bounded_all_at_boundary`: all inputs at d accepted with
  saturated numerators (d², d³, bytes 255); any single input at d+1
  rejected with zeroed outputs, others at d or at 0, for d in
  {1, 2, 255, 256}.
- `final_replay_interleaved_reopen_cycles`: Quint open 20 (blurred)
  full take/drop fx sequences, a partial open-0 cycle interleaved on
  the same sim, then reopening open 20 twice with identical candidate
  and plan — no state leaks across open arguments.

## Final window tests (`window/backdrop_final_window_test.odin`, `#+test`)

- `backdrop_final_transparent_unsupported_allocation_failure_every_slot`:
  a transparent request under unsupported material (success path
  publishes Transparent with no fallback) failing acquisition at each
  of the five slots — mapped failure, acquired prefix, five-token plan
  recorded once `.View` is held, publication only after `.Delegates`,
  balanced reverse release, native-close counts, repeated cleanup
  emitting nothing.
- `backdrop_final_reopen_blurred_after_downgrade_life`: one `Window`
  through a downgraded blurred life, then the same blurred request
  publishes blurred again with a seven-token plan; a fresh reduced
  sample downgrades and sticks anew, and the result reports the
  downgraded snapshot.
- `backdrop_final_layer_replaced_on_published_fallback`: a published
  solid fallback snapshot is bit-identical after layer replacement
  (exactly one display scheduled) and after a repeated reduced sample
  (no display scheduled).

## Sweep portable tests (`window/backdrop/backdrop_sweep_test.odin`, `#+test`)

- `sweep_denominator_table_and_token_indices`: `denominator_ok`
  over 0..600 plus huge values (exactly 1..256 admitted), and
  setup/release token acceptance over indices -5..12 for every
  valid surface against the numeric plans; every unknown surface
  code (3..255) has the defensive count 3 but no token at any
  index.
- `sweep_unknown_surface_decisions_exhaustive`: every unknown
  surface code × reduced × supported × titlebar against
  transcribed first-match `resolve`, reduced refresh downgrading
  every unknown code, the snapshot gate accepting only held
  count 3 with delegates complete, and every unknown fallback
  code suppressing chrome.
- `sweep_byte_zero_denominator_and_huge_inputs`: `byte_round(·, 0)`
  is 0 even for the maximum numerator; denominator-1 scaling up
  to 2^56; a maximum-u64 input in any blend position (and a
  maximum denominator) rejected with zeroed outputs; the largest
  finite f32 values of both signs rejected in every position.
- `sweep_channel_byte_monotone_in_channels`: `over_channel_byte`
  non-decreasing in source channel c and clear channel k,
  exhaustive for d ≤ 12.
- `sweep_double_blend_byte_characterization`: composed
  double-blend alpha (over d³) and channel (over d⁴) bytes
  satisfy the nearest-integer characterisation (ties up) and
  channel byte ≤ alpha byte, exhaustive for d ≤ 6; numerator
  associativity itself is in the audit suite.

## Sweep window tests (`window/backdrop_sweep_window_test.odin`, `#+test`)

- `backdrop_sweep_config_valid_surface_codes`: `config_valid`
  accepts exactly surface codes 0, 1, 2 over all 256 byte values.
- `backdrop_sweep_combined_capabilities_publication`: blurred and
  transparent requests under both reduced transparency and
  unsupported material publish the solid reduced-transparency
  fallback (reduced wins) with the three-token plan; opaque
  requests under both samples publish solid with no fallback and
  the titlebar kept; a `.Timer` acquisition failure under
  combined samples retains the reduced-reason fallback live and
  in the result, drained and released exactly once.
- `backdrop_sweep_waiting_unpublished_and_nil_seed`: nil
  visibility seeding is a no-op; while `frame_deferral == .Waiting`
  and nothing is published, layer replacement, refresh and a
  rising visibility sample mark neither dirty nor stale and
  request no display (the rising sample only caches the bit).
  Teardown latches the stop gate from `Starting` before `finish`,
  then drains tokens with exactly one native close and three
  releases.
- `backdrop_sweep_starting_partial_prefix_teardown`: regression
  for the attempt-7 failure — a `Starting` partial prefix with no
  latched failure refuses `finish`/cleanup untouched (no release,
  no close), then after `window_request_close` unwinds to
  `Closed` with the prefix released exactly once, no double
  release, an invalid result appearance and no failure.

## Darwin-native tests (`window/backdrop_darwin_window_test.odin`, `#+test`, darwin)

Bounded test-owned windows/views without activation or a run loop:

- `backdrop_darwin_layer_flags_and_solid_backing`: nil color fails both
  endpoint checks, solid backing alpha 1, clear alpha 0, capability
  probes run, layer forced nonopaque with no background on a
  transmitting plan and on an initial fallback.
- `backdrop_darwin_blurred_hierarchy_downgrade_and_token_unwind`: a
  `.Text_Client` alpha view in the full blurred hierarchy verifies
  (including root hit testing), `bd_apply_solid_backing` downgrades
  and re-verifies opaque with the effect hidden, and the seven tokens
  unwind in reverse with independent disconnect/release observation.
- `backdrop_darwin_occlusion_guards_and_stale_timer`: non-Live,
  stopped, unbound and pre-seed sessions leave the visibility cache
  untouched; a falling edge on a real never-fronted window caches
  without marking stale; nil and mismatched timer senders are
  rejected by `ak_health_tick`.
- `backdrop_darwin_text_client_alpha_view_ime_round_trip`: an
  initialized `.Text_Client` alpha MTKView (transparent plan,
  cached-class reuse, exact-class protocol conformance, identical
  responder IMPs, inherited-ivar IME attach/detach) plus an
  initial-fallback `.Text_Client` view.
- `backdrop_fake_per_token_view_failure_independent_counts`: the fake
  injects failure before each of the seven blurred-plan tokens
  (partial prefix rolls back locally with independent
  disconnect/close/release counts, nothing publishes, repeated
  cleanup adds nothing) and a post-token-7 tracking failure holding
  the full prefix until cleanup.

## Second-round portable tests (`window/backdrop/backdrop_verify2_test.odin`, `#+test`)

- `verify2_visibility_transition_full_table`: all eight
  seeded/was/now combinations against the explicit edge table.
- `verify2_blend_boundaries_per_position_extremes`: at d in
  {1, 2, 255, 256}, any single input at d+1 rejected zeroed with the
  others at d or at 0, and exactly d accepted against the u128
  oracles, in every position.
- `verify2_byte_round_above_range`: exact multiples scale by 255 and
  off-multiples satisfy the nearest-integer characterization above
  the byte range, at denominators up to 256^3.
- `verify2_alpha_byte_partition_with_complement`: complementary
  alpha bytes sum to 255, or 256 exactly at a double tie, for d ≤ 32.
- `verify2_color_two_bad_components`: pairs of bad f32 bit patterns
  (above one, negative infinity, largest finite) rejected in every
  pair of positions; exact-one and signed-zero pairs accepted.
- `verify2_replay_reduce_retains_plan_every_open`: for every Quint
  open argument, full take publishes, reduced refresh downgrades a
  transmitting candidate sticky with chrome off while the held plan
  is unchanged, the downgraded gate count is the solid count, an
  interleaved second sim does not disturb the first, and the drain
  is balanced deep-first.

## Second-round window tests (`window/backdrop_verify2_window_test.odin`, `#+test`)

- `backdrop_verify2_publish_verified_gates_and_no_schedule`: nil,
  unpublished, identical and invalid candidates publish nothing and
  move neither snapshot; a verified downgrade moves both together
  with no display request and no dirty marking, and one coalesced
  invalidation afterwards requests exactly one display.
- `backdrop_verify2_in_draw_folding_and_waiting_coalesce`: a
  downgrade applied in draw folds into the current draw (no
  display, dirty or deferred flag), then one clean invalidation
  displays once, and a Waiting invalidation marks dirty only.
- `backdrop_verify2_fail_token_opaque_and_transparent_plans`:
  per-token `.View` failure at every token of the opaque and
  transparent plans — mapped `.View` failure, private candidate,
  independent disconnect/close/release counts for the held prefix,
  balanced repeated cleanup with no double release.

## Second-round Darwin tests (`window/backdrop_verify2_darwin_window_test.odin`, `#+test`, darwin)

- `backdrop_verify2_darwin_opaque_recheck_and_layer_reseed`: on a
  real layer-backed opaque hierarchy, an unchanged `bd_recheck_ex`
  reports no change and touches no snapshot, and a stale layer
  identity is reseeded with exactly one reported change.
- `backdrop_verify2_darwin_failed_verify_retains_snapshots`:
  `alphaValue` below 1 fails `bd_verify` and `bd_recheck_ex`,
  latches `.View`, and leaves both snapshots at the last verified
  result; restoring alpha verifies again.
- `backdrop_verify2_darwin_verify_negative_branches`: titlebar
  mismatch and missing content view fail opaque verification, and
  wrong material, a hidden effect, and an opaque layer each fail
  blurred verification; every restoration verifies again.

## Third-round portable tests (`window/backdrop/backdrop_verify3_test.odin`, `#+test`)

- `verify3_snapshot_gate_full_grid`: the publication gate over
  held counts -2..10 and both delegate states for five candidates
  (valid surfaces plus reduced/unsupported-style opaque fallbacks) —
  publication iff the held count equals the candidate surface's
  plan count and delegates completed, with the published value
  identical to the candidate or the invalid zero value.
- `verify3_blend_wide_lcg_full_domain`: 20000 fresh-LCG samples
  over the full `d ≤ 256` domain against the u128 oracles, with
  numerator bounds and nearest-integer byte characterisation for
  the alpha, channel and clear bytes.
- `verify3_resolve_surface_chrome_agreement`: over the whole valid
  grid, `resolve` and `resolve_surface` agree on surface/fallback
  and the candidate titlebar flag equals `chrome(wanted, fallback)`,
  with precedence pins (opaque ignores both samples, reduced beats
  unsupported, unsupported affects only blurred).

## Third-round window tests (`window/backdrop_verify3_window_test.odin`, `#+test`)

- `backdrop_verify3_metrics_failure_retains_snapshot`: initial
  metrics failure after a successful init hook records `.Metrics`,
  keeps the committed snapshot live, and unwinds balanced with the
  snapshot retained in the result.
- `backdrop_verify3_prepare_loop_failure_retains_snapshot`:
  prepare-loop failure on a live window records `.Wake`, never
  activates the loop, keeps the published snapshot, and unwinds
  balanced.
- `backdrop_verify3_visibility_edges_coalesce`: duplicate visible
  and falling samples schedule nothing and mark nothing stale; one
  rising edge marks stale with exactly one display request, and a
  repeated visible sample coalesces.

## Third-round Darwin tests (`window/backdrop_verify3_darwin_window_test.odin`, `#+test`, darwin)

- `backdrop_verify3_darwin_token_stack_remove_and_overflow`: pure
  token-stack bookkeeping — middle removal preserving order (the
  `ak_close_native` content-token case), absent-token removal as a
  no-op, reverse pops, empty-stack behaviour, and the fixed
  seven-token capacity dropping further pushes.
- `backdrop_verify3_darwin_recheck_reentrancy_and_unpublished_guards`:
  a nested recheck inside `in_appearance` passes trivially moving
  no snapshot; geometry/front rechecks and the visibility sampler
  on an unpublished or nil window record no failure.
- `backdrop_verify3_darwin_health_recheck_falling_branch`: on a
  real never-fronted opaque hierarchy, the health recheck caches
  the falling edge, marks nothing stale, moves no snapshot and
  records no failure.
- `backdrop_verify3_darwin_order_front_out_occlusion_consistency`:
  on a real opaque hierarchy seeded not-visible, `orderFront:`
  (without activation) followed by an occlusion sample leaves the
  cached bit equal to a fresh sampler read, marks metrics stale
  exactly on the rising edge, and moves no snapshot or failure;
  `orderOut:` then caches not-visible with no failure.

## Fourth-round portable tests (`window/backdrop/backdrop_verify4_test.odin`, `#+test`)

- `verify4_channel_factorization_and_alpha_invariance`: for
  `d ≤ 16`, equal channels factor (`over_channel(d,c,a,c,b) ==
  c·over_alpha(d,a,b)`, also against the u128 oracle), and when
  `c·d == k·b` the channel numerator is exactly `c·d²` for every
  source alpha — the invariance case the monotonicity suites do
  not cover.
- `verify4_refresh_toggling_sequence_sticky`: the reduced setting
  toggled false,true,false,true,false over every surface/titlebar
  — identity before the first downgrade, the sticky opaque
  reduced candidate (chrome off) from then on, opaque candidates
  unchanged throughout; an invalid transmitting candidate keeps
  its invalidity through the downgrade and stays downgraded.
- `verify4_lcg_open_prefix_drain_sequence`: 300 randomized cycles
  on one carried sim state — Quint open argument decoded as in
  the independent suite, a random plan prefix taken, publication
  iff the prefix is full, deep-first drain of exactly the held
  tokens, and no publication from the drained state.

## Fourth-round window tests (`window/backdrop_verify4_window_test.odin`, `#+test`)

- `backdrop_verify4_loop_exit_retains_snapshot`: the loop returning
  with no recorded stop latches `.Loop_Exited` after a successful
  loop begin, keeps the committed blurred snapshot live and in
  the result, and unwinds balanced with exactly one native close.
- `backdrop_verify4_second_loop_begin_is_noop_no_failure`: a
  second `window_loop_begin` while the loop is active refuses
  without recording a failure or disturbing the loop or the
  snapshot; a recorded close then ends the loop cleanly (no
  `.Loop_Exited`) and retains the snapshot in the result.

## Fourth-round Darwin tests (`window/backdrop_verify4_darwin_window_test.odin`, `#+test`, darwin)

- `backdrop_verify4_darwin_token_stack_empty_duplicate_and_double_release`:
  pure token-stack edges — removal and pop on an empty stack,
  duplicate tokens (removal takes the first occurrence, the rest
  pop in reverse), a repeated `bd_release_tokens` as a no-op, and
  reuse of the drained stack. No native objects are created.

## Fifth-round portable tests (`window/backdrop/backdrop_verify5_test.odin`, `#+test`)

- `verify5_blend_bounded_return_order_regression`: direct regression
  for the last verify failure (`verify4_channel_factorization...`
  bound `blend_bounded`'s first return to the channel oracle) —
  exhaustive for `d ≤ 16`, both returns bound by name and checked
  against their own u128 oracles (first = alpha numerator, second =
  channel numerator), the alpha/channel bytes derived from each
  return, explicit distinguishing tuples where alpha ≠ channel
  (`d=4`: 10 vs 16; `d=256`: 36864 vs 8617984) that a swapped binding
  fails, and rejection zeroing both returns.
- `verify5_alpha_channel_affine_steps`: exact finite differences
  exhaustive for `d ≤ 20` — alpha steps `d-b` (in a) and `d-a`
  (in b); channel steps `a·d` (in c), `b·(d-a)` (in k), and
  `k·(d-a)` (in b).
- `verify5_plan_nesting_and_token_inverse`: `setup_token` /
  `release_token` inverse agreement over indices -2..9 for every
  surface, plan counts 3/5/7 differing by 2, and exact token-set
  nesting (opaque ⊆ transparent ⊆ blurred, growths {3,6} and {4,5}).
- `verify5_open_bijection_and_interleaved_drains`: the Quint open
  encoding `r + 3·red + 6·cap + 12·title` is a bijection over
  k in 0..23; for every paired (k, 23−k) opens, a partial B never
  publishes, a full A publishes, B drains deep-first re-emitting
  nothing, and A's gate is undisturbed before its own drain.

## Fifth-round window tests (`window/backdrop_verify5_window_test.odin`, `#+test`)

- `backdrop_verify5_wake_failure_on_close_retains_and_reopens`: a
  requested close with the loop active whose `loop_wake` fails
  latches `.Wake` (no `.Loop_Exited` on loop end), retains the
  committed blurred snapshot until cleanup clears only the live
  snapshot, unwinds balanced with one native close, and the same
  `Window` storage reopens Transparent with no leaked failure.
- `backdrop_verify5_timer_failure_transparent_retains_snapshot`:
  `.Timer` acquisition failure on a transparent, titlebar-off
  request retains the committed Transparent/`None` snapshot with
  the five-token plan recorded, balanced release, and the snapshot
  in the result under `.Timer`.

## Sixth-round portable tests (`window/backdrop/backdrop_verify6_test.odin`, `#+test`)

- `verify6_affine_steps_at_max_denominators`: the exact alpha,
  channel and premul finite-difference steps of verify5 at
  d in {255, 256} on boundary values {0, 1, d-1, d} — the region
  where the u64 intermediates are largest.
- `verify6_color_all_components_same_pattern`: all four components
  carrying the same f32 bit pattern at once (signed zero, exact
  one, largest below-one, smallest/largest subnormal and normal
  admitted; above-one, negative values, infinities, quiet and
  signaling NaNs and the largest finite rejected).
- `verify6_refresh_invalid_fallback_codes`: for every unknown
  `Backdrop_Fallback` code 3..255, opaque candidates are unchanged
  by refresh under either setting, and transmitting candidates
  (valid or invalid) are unchanged when not reduced and lowered
  to the reduced opaque fallback, validity preserved, when reduced.
- `verify6_channel_extreme_corners_exhaustive_alpha_clear`: every
  (a, b) at d = 256 for the four extreme (c, k) corners
  {(256,0), (0,256), (256,256), (0,0)} against the u128 oracles,
  the channel ≤ alpha·d bound, and the nearest-integer byte
  characterisation for both bytes.

## Sixth-round window tests (`window/backdrop_verify6_window_test.odin`, `#+test`)

- `backdrop_verify6_timer_failure_opaque_retains_snapshot`:
  `.Timer` acquisition failure on the opaque titlebar-on plan
  retains the committed Opaque/`None` snapshot with the three-token
  plan recorded, balanced release, and the snapshot in the result
  under `.Timer`.
- `backdrop_verify6_reopen_after_metrics_failure`: a metrics
  failure after a successful init retains the committed blurred
  snapshot and unwinds balanced; the same `Window` storage then
  reopens Transparent with a fresh snapshot, no leaked `.Metrics`
  failure, and a clean result.

## Sixth-round Darwin tests (`window/backdrop_verify6_darwin_window_test.odin`, `#+test`, darwin)

- `backdrop_verify6_darwin_hit_test_clear_region`: on a real
  blurred hierarchy, shrinking the MTK view so the root centre
  misses it makes `bd_hit_reaches_view` and `bd_verify` fail;
  restoring the full frame verifies again.
- `backdrop_verify6_darwin_release_one_zero_window_all_tokens`:
  `bd_release_one` for every token kind on a zero `Window` is a
  no-op (pointers nil, visibility flags clear).

## Reproducing

Only the verify step executes these suites (none and speed modes):

    odin test window/backdrop -vet -o:none -define:ODIN_TEST_RANDOM_SEED=12345 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
    odin test window -vet -o:none -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true

No result is asserted by this file; the full log and exit codes live
in the verify step's evidence directory and
`.raven/window-backdrop-verify.log`.

## Consumer (`window/backdrop/consumer/`)

One resident scope, four attempts (opaque, transparent, blurred, blurred
reopen) through `window.run_resident` + `scene_paint` hooks with a
fractional straight clear. Per attempt, read-only native inspection in
the first draw checks the snapshot, window opaque/background alpha,
titlebar flag, `alphaValue 1`, view `isOpaque` false on transmitting
surfaces (the original MTK class used for opaque also reports false, so
window opacity is the opaque witness), layer existence and nonopacity,
hierarchy order (effect below MTK for blur), first responder,
and an actual `hitTest:` reaching the MTK view. Ended results must be
settled and successful with the matching verified appearance. The exact
`BACKDROP_CONSUMER_OK` line prints only when opaque, transparent,
blurred, resumed and hit all pass.

## Replay (`window/backdrop/replay/`)

All 100 Quint traces (60 steps, seed 12345, invariant `safe`) compare
every column including `fx` and `beforeDepth`; illegal actions and
malformed/out-of-range arguments return failure. `--directed` executes
all five directed runs from `appearance.qnt` in full
(`effectFailureTest`, `attachmentFailureTest`, `deniedTest`,
`trackingFailureTest`, `nativeTest`, including complete drop fx
sequences and close accounting); `--negative` requires every mutated
column to be rejected.

## Controls (`window/backdrop/controls.py`)

In a fresh evidence directory: a separate Lean driver importing the
audited `Backdrop` module and evaluating `resolve`/`chrome`/`refresh`/
`setup`/`snapshot`/`premul`/`over`/`channel`/`byte` against the Odin
vectors and an independent Python oracle (all three must agree);
1x/2x `scene_paint.capture` samples over dark and light fractional
clears (clear-only, translucent quad over clear, opaque panel,
translucent quad over panel, opaque patch, and rendered labels),
with exact endpoint alpha, fractional blended alpha, an exact
sample-count guard, and Lean/Odin rational agreement with the GPU
readback; directed replay and corrupted-trace rejection; portable
package isolation (`deps.py window/backdrop` closure is exactly the
portable package, a native-import scan of `window/backdrop/*.odin`,
and `darwin_imports.py .`); and eight isolated mutations (alpha
`over_alpha`, blurred plan length, protocol adoption, the snapshot
publication gate, the `blend_bounded` source-alpha rejection, the
byte-rounding tie term, Darwin layer opacity in
`backdrop_darwin.odin`, and Darwin MTK disconnect ownership in
`backdrop_darwin.odin`), each requiring the baseline pass, failure
at the named target test assertion, and a passing restored baseline.
The mutations run on a staged copy of the checkout in the evidence
directory (`vendor/` symlinked read-only, staged baselines pass
first), so the original inputs are never rewritten during a run.
Logs are kept per command in the evidence directory; stdout is
`BACKDROP_CONTROLS_OK` alone on success.

## Not covered automatically

Actual WindowServer compositing over the desktop, visual blur quality
and legibility, titlebar traffic-light interaction, live IME composition
typing, physical display migration, and sleep/wake are on-device checks.
Offscreen capture and hierarchy readback do not prove them.
