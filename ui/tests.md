# Scene and input verification

Run `mise run test:ui` for Odin tests, Quint replay and Lean audit. Run
`mise run verify:scene` separately for TLC. Generated logs stay under
`.raven`. The coordinator observed the following results on dev-2026-12.

- 40 Odin tests passed with allocation tracking.
- The replay runner matched 100 traces of up to 60 steps at seed 12345.
  Changing a commit's expected hit from 2 to 1 caused the runner to reject
  that trace at step 16 with exit code 1.
- TLC explored 1,646 distinct states with no invariant violation. This covers
  the seven fixture scenes and discrete probes defined in `scene.qnt`.
- Raven audited the Lean integer interval model. Floating-point rounding,
  memory management and native delivery are outside this theorem scope.

## Coverage

### Contract and boundary tests (Odin, 40 tests in `ui/scene_test.odin`)

The requirement-to-test table is in `ui/implementation.md` under "Test coverage". The tests are:

- Geometry: `test_rect_rejects_nonfinite_and_negative`, `test_nonfinite_points_always_miss`,
  `test_ordinary_and_overlay_edges`, `test_fractional_f32_endpoints`, `test_overflowed_maximum`,
  `test_viewport_must_be_representable`, `test_raster_bounds_are_exact`.
- Clips and picking: `test_clip_snapshots_after_nested_pops`, `test_touching_disjoint_and_empty_clips`,
  `test_pick_order_decoration_and_blockers`, `test_shared_edges_zero_sizes_and_negative_origins`.
- Builder errors, rollback and ownership: `test_builder_rejects_nonfinite_geometry_in_every_field`,
  `test_negative_sizes_are_rejected`, `test_builder_error_matrix_and_rollback`, `test_abort_retains_capacity`,
  `test_growth_with_many_targets`, `test_allocation_failure_rolls_back_at_every_point`,
  `test_failed_commit_keeps_committed_scene_under_allocation_failure`,
  `test_teardown_frees_both_buffers_and_zeroes_owner`, `test_two_windows_with_equal_ids_are_isolated`,
  `test_id_allocation_is_unique_and_exhaustible`.
- Input: `test_press_b_reorder_move_outside_release_over_a`, `test_removal_cancels_capture_and_blurs_with_old_ids`,
  `test_fully_clipped_target_stays_registered`, `test_duplicate_down_repeated_cancel_late_up`,
  `test_nonfinite_events`, `test_down_on_miss_blocker_or_nonfocusable_clears_focus`, `test_focus_requests`,
  `test_focus_transfer_during_capture_leaves_capture`, `test_loss_of_focusability_blurs_but_keeps_capture`,
  `test_deactivate_with_different_owners`.
- Delivery and close: `test_reentrant_changes_are_deferred_in_order`, `test_commit_from_sink_is_deferred`,
  `test_close_delivers_effects_then_releases`.
- Allocator tests use `core:mem` `Tracking_Allocator`, plus a budgeted failing allocator
  that is swept from budget 0 up to success. They check zero leaks and zero bad frees.

### Differential tests

- **In-package.** `test_fixture_matrix_matches_independent_sets` checks every scene kind 0..6 at each
  probe coordinate against `expected_hit`. That is a set table written from the geometry rules and
  paint order, not from the pick code. It runs with and without the decoration.
- **Against the model.** The replay runner (`ui/replay/main.odin`) compares all 16 columns on every
  row. It drives the real builder and dispatch from `op` and `arg` only. It was run by the coordinator and
  independently in `ui/review.md` (100 traces at seed 12345, 50 at seed 42, plus the hand-written trace).
- **Negative check.** `wrong_winner.itf.json` must exit 1. It does (`field hit: expected 1, actual 2`),
  see `ui/review.md`.

### Corrective pass (five follow-ups from `ui/review.md`)

All 40 tests passed after adding the following cases.

- `test_saturated_queue_reports_failed_deferred_commit`: a full queue makes `commit_frame` return
  `Queue_Full` (not `Deferred`), discards staging, sets `deferred_error`, keeps the committed scene.
- `test_close_is_guaranteed_when_queue_is_saturated`: `window_close` from a sink with a full queue still
  closes after queued changes run; zero leaks.
- `test_builders_are_rejected_while_close_delivers` and
  `test_open_builder_is_discarded_when_close_is_requested_from_sink`: `begin_frame`, builders and
  `commit_frame` return `Not_Initialized` during close; an open builder is discarded.
- `test_raster_bounds_reject_nonfinite_results`: hand-built clips that overflow the extent are rejected.
- `test_failed_commit_keeps_committed_scene_under_allocation_failure` now warms both buffers so the
  failure happens mid-build, and asserts the failure occurred and `Allocation_Failed` is returned.

Commands to run from the checkout root: `odin check ui -no-entry-point -vet`, `odin test ui -out:.raven/ui-test`,
`mise run test:ui`.
