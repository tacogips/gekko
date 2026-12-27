# Window package test evidence

All 62 tests passed on macOS. Raven audited 33 theorems in
`Coordinates.lean` and replayed 100 traces of the Quint lifecycle model.
Use `mise run test:window` to reproduce these checks.

The demo ran through `--smoke` with exit status 0. It presented 800 × 600
points at 2×, resized to 920 × 680 points (1840 × 1360 pixels), observed
pointer movement and scroll deltas (23, −37), settled the changed frame
and closed. The smoke callbacks ignore unrelated native pointer events.
Use `mise run smoke:window` on an interactive Mac.

## Contract tests (already in `window_test.odin`)

The existing suite maps onto the `design.md` acceptance list as follows.

| Contract | Tests |
| --- | --- |
| Coordinate flip, round trip, outside drag, invalid input, scale independence | `coordinates_flip_and_round_trip`, `coordinates_outside_drag_is_not_clamped`, `coordinates_reject_invalid`, `coordinates_ignore_backing_scale` |
| Modifiers, focus deduplication | `modifier_flags_map`, `focus_changes_are_deduplicated` |
| Metrics, frame decisions | `metrics_validity`, `frame_decisions`, `invalid_frame_metrics_skip_instead_of_drawing` |
| GPU accounting, bounded diagnostic, no wrap, last-completion failure, timeout then late completion, immediate and out-of-order completion | `gpu_*`, `failure_text_is_bounded_and_first_failure_wins`, `failure_on_the_last_completion_is_reported_after_the_barrier`, `drain_timeout_is_sticky_and_late_completion_is_safe`, `immediate_completion_during_commit_is_accounted`, `two_out_of_order_completions_settle_only_when_both_finish`, `async_gpu_failure_is_found_by_the_health_poll_while_clean` |
| Config validation, preflight, nested run refusal | `config_validation`, `preflight_failures_precede_acquisition`, `nested_run_is_refused_and_flag_is_released` |
| Ordered acquire and release, failed startup at each slot, init rejection pairs with close, close inside init, front, sample and wake failures, unexpected loop exit | `full_session_orders_acquire_and_release`, `startup_failure_at_each_slot_releases_only_the_acquired_prefix`, `init_rejection_still_pairs_with_close`, `close_inside_init_skips_the_loop`, `native_front_sample_and_wake_failures`, `unexpected_loop_exit_is_a_failure` |
| Close from each callback, duplicate native close, sequential sessions, idempotent cleanup, refused cleanup | `close_from_each_callback_stops_delivery`, `duplicate_native_close_is_not_closed_twice`, `sequential_sessions_use_fresh_state`, `cleanup_is_idempotent_and_never_double_releases`, `cleanup_is_refused_before_drain_or_during_a_callback` |
| Frame cycle, skips, contract violation, abandoned frames, resize and scale, invalidation inside draw, pointer dispatch | `frame_cycle_*`, `skipped_frames_retain_the_dirty_request`, `contract_violation_fails_the_run_without_submission`, `rejected_and_unpresentable_frames_are_abandoned`, `resize_and_scale_changes_publish_before_drawing`, `invalidation_inside_draw_survives_and_defers_display`, `pointer_events_reach_the_host_and_requests_defer_inside_dispatch` |
| Single `keyDown:` dispatch in text-client mode, class collisions, one-to-one binding, detached inertness, class cache | `text_client_class_has_exactly_one_key_down_dispatch`, `class_collisions_and_incomplete_installers_are_rejected_unregistered`, `normal_class_binds_one_to_one_and_detached_is_inert`, `class_cache_reuses_registered_classes` |

Design items with no windowless test: scroll deltas and units, key-up and flags-changed forwarding, hover through the tracking area, window delegate callbacks, `viewDidChangeBackingProperties`, minimize and restore, and the production draw path. They need a real window and are covered only by the smoke run. Scroll sign and unit semantics have no pure function to test; they are checked by the smoke script against the native event.

## New boundary and differential tests (`boundary_test.odin`)

Differential tests compare production procedures with an independent reference written inside the test from the specification. They do not call the production code twice.

| Test | Kind | What it checks |
| --- | --- | --- |
| `boundary_coordinates_extreme_operands` | boundary | `max(f64)` extents, epsilon extents, zero and negative extents, overflow of each result component in both directions, infinities in every operand slot, zeroed output on rejection |
| `boundary_containment_is_half_open_at_every_edge` | boundary | left and top inclusive, right and bottom exclusive, one binary step either side, NaN and infinities outside, empty or negative extents contain nothing |
| `boundary_pixel_extent_limits` | boundary | 0.999 rejected, 1 accepted, truncation, inclusive `1e9`, exclusive beyond, NaN, infinity, negative |
| `boundary_narrow_limits` | boundary | `max(f32)` and `min(f32)` accepted, twice either rejected, infinity and NaN rejected |
| `boundary_metrics_each_field_matters` | boundary | negative and zero scale, tiny scale, negative pixels, each of the five fields breaks equality, scale-only change differs, NaN never equals itself |
| `boundary_gpu_diagnostic_capacity_and_destination` | boundary | diagnostic exactly at and one past capacity, short and empty destination, empty first diagnostic stays first, success publishes nothing |
| `boundary_gpu_snapshot_edge_states` | boundary | nothing submitted is settled, saturated counter, failure on the last completion |
| `differential_coordinates_match_integer_reference` | differential | 4 × 4 × 4 × 4 × 49 points in quarter-point units against exact `i64` arithmetic: forward map, exact inverse, inverse of the reference point, and the half-open equivalence `0 ≤ x < W ∧ 0 ≤ y < H ⇔ a ≤ u < a+W ∧ b < v ≤ b+H`, mirroring `Coordinates.lean` |
| `differential_coordinates_translation_and_displacement` | differential | common translation invariance, horizontal displacement kept, vertical displacement negated, over 36 shift pairs |
| `differential_coordinates_ignore_scale_by_construction` | differential | integer scaling of every operand scales the output (`F_scale`) |
| `differential_modifiers_match_bit_table` | differential | all 256 combinations of the eight documented bits against an explicit table, with noise in the low 16 and high bits, and each single bit |
| `differential_focus_matches_transition_model` | differential | all 4096 sequences of six (key, responder) observations against an edge-counting model |
| `differential_frame_decision_matches_priority_table` | differential | all 2048 combinations of the eleven conditions against a skip-outranks-fail table, plus a negative extent |
| `differential_gpu_accounting_matches_sequential_model` | differential | 300 deterministic traces of 40 submit, success and failure operations against a sequential counter model, checking every counter, `settled`, `outstanding` and the first diagnostic after each step |

The reference values in the coordinate sweep are dyadic (multiples of a quarter), so the `f64` arithmetic is exact and equality is bitwise, not toleranced. Rounding of non-dyadic inputs is not covered, in line with the scope note in `Coordinates.lean`.

## Corrective-pass tests (`corrective_test.odin`)

Added with the corrective pass recorded in `implementation.md`. `Fake` gained a `front_script` hook (`fake.odin`).

| Test | What it checks |
| --- | --- |
| `close_requested_during_front_is_clean_not_a_front_failure` | host close during a failing front gives `Failure.None` / `Reason.Requested`, no sample, display or run loop, one close, five releases |
| `front_failure_without_close_still_fails` | front failure with no close request still reports `Failure.Front` |
| `saturated_submission_counter_never_calls_the_draw_hook` | saturated counter fails with `Failure.Submission` before `draw` runs |
| `focus_while_gated_neither_delivers_nor_latches` | focus applied after stop reaches neither the host nor the stored focus state |

Expected `odin test window` total after this pass: 62 tests (per the implementer's count; not confirmed by a run).

Still without tests: deferred display, `MAX_RESAMPLES`, nested draw, detached-IMP dispatch, demo smoke-input isolation, and the per-axis nonzero scroll check in `send_synthetic_scroll`.

## Waker tests (`waker_test.odin`)

| Test | What it checks |
| --- | --- |
| `waker_owner_refusals_coalescing_and_release` | with fake native steps: refusals acquire nothing, one source per owner, coalescing, a signal during the call gives one more call and never nests, copies and other threads are refused, release from the call is `.Busy`, one invalidation and one drop |
| `waker_native_delivers_across_threads` | the real source on the main run loop, no window or application object: 1,000 rounds of one signal to a sleeping loop (each within 1 s), a burst of 100,000 signals, one delivery after it, and none after release |

Mutation controls run by hand: clearing the pending word after the call fails the first test; not waking the run loop fails the second.
