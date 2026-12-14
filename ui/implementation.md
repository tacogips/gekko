# Gekko ui: implementation record

Slice: scene and input layer for macOS clients (pure logic, no AppKit or Metal
imports). Odin dev-2026-12, `core:` only. No Rust source was consulted or copied.
The native renderer is owned separately in `metal/`.

See [verification results](tests.md).

## Files

| File | Role |
| --- | --- |
| `ui/geometry.odin` | `Rect`, `Bounds`, `Clip`, closed/half-open tests, f32 overflow rule, raster bounds |
| `ui/scene.odin` | `Window`, double-buffered builder, clip stack, command list, picking, ID allocation |
| `ui/input.odin` | effects, capture/cancel/focus transitions, commit reconcile, deferred delivery, close |
| `ui/scene_test.odin` | Odin tests (`odin test ui`) |
| `ui/scene.qnt` | finite independent Quint model, invariant `safe` |
| `ui/replay/main.odin` | test-only runner; imports `../../vendor/raven/quint-odin` and the parent `ui` package |
| `ui/Geometry.lean` | integer interval proofs (core Lean, `omega`) |

`ui/scene.qnt` was edited on disk by someone else while I worked: the state variable
`variant` became `frameKind` (the history column stays `pvariant`). I kept that and
the replay compares the `frameKind` column.

## Ownership

- One `Window` owns one committed scene, one staging scene and one input state
  (`capture` C, `focus` F). Pass it by pointer; never shallow-copy it.
- Each of the two `Buffer`s owns a `[dynamic]Command` and a `[dynamic]Clip`
  allocated from `Window.allocator`, which the caller guarantees outlives the window.
- `Command` stores values only (rect, effective clip snapshot, color, ID, flags).
  No client objects, event pointers, Objective-C handles or frame memory.
- `window_commands` is a borrowed view of the committed buffer. It is valid until
  the next successful `commit_frame` or `window_close`. A renderer that needs the
  commands longer must copy them. After a commit the previous buffer becomes
  staging and is only cleared by the next `begin_frame`.
- IDs are window-local `distinct u64`, 0 means none. The client derives them from
  logical identity (never array index, pointer or frame order) and must not reuse a
  retired ID for another entity. `window_allocate_id` is a helper; exhaustion
  (`max(ID)` handed out) returns `ok = false`, i.e. an allocation failure.
  Retired-ID reuse is a client contract and is not enforced by the library.
- `window_close(w, sink, user)`: deactivate (cancel, then blur), deliver effects,
  then delete both buffers' arrays with the owning allocator and zero the owner.
  Later calls fail closed (`Not_Initialized`, empty effects). Client routes are the
  client's; this layer only promises not to touch them before delivery ends.

## Frame transaction

`begin_frame` (one builder at a time, validates the viewport, installs the root
clip) then `push_clip`/`pop_clip`/`add_decoration`/`add_blocker`/`add_target`, then
`commit_frame` or `abort_frame`.

- Any error invalidates the build: the first error is kept and every later builder
  call returns it without touching storage. A failed `push_clip` is never dropped
  silently.
- `commit_frame` fails on a stored error or unbalanced clips; the failure discards
  staging (capacity retained) and leaves committed commands, C and F unchanged,
  with no effects.
- Success swaps buffers, then reconciles IDs once: Cancel(C) if C is gone, Blur(F)
  if F is gone or no longer focusable, in that order, naming the old IDs.
- A fully clipped target stays registered. A zero-width or touching closed target
  can still be hit although a zero-area fill draws nothing.

## Geometry decisions

- A command picks one `Hit_Mode` for both its rect and every clip boundary,
  including the viewport. Clips keep raw endpoint pairs (equality preserved) until a
  point is tested.
- Right and bottom are f32 sums. Overlay tests clamp an overflowed `+Inf` maximum
  to `F32_MAX`; ordinary tests compare directly to the computed maximum.
- Inverted intersections become `EMPTY_CLIP`, which stays empty until popped.
  Touching intersections are nonempty zero-size clips.
- `raster_bounds` returns the exact clipped rect; it is never expanded for
  inclusive input.

## Reentrancy

Effects are returned by value (at most three) and delivered by `deliver`. While a
sink runs, `input_*`, `request_focus`, `deactivate` and `commit_frame` are queued in
a fixed 16-entry FIFO and executed, with their own effects delivered, after the
current batch. A deferred commit returns `.Deferred`; its real result is
`Window.deferred_error`. Overflow of the queue increments `pending_dropped` and the
change is lost (a dropped Cancel would be repaired by the next commit or
deactivation), with two exceptions below.

### Corrective pass: close and saturation

- **Close is never dropped.** `window_close` from a sink sets `Window.close_requested`
  instead of using a queue slot. `deliver` runs the close after every earlier queued
  change has run. Changes submitted after the request are ignored.
- **Failed deferred commit is reported.** If the queue is full, `commit_frame`
  returns `Queue_Full` (new last `Frame_Error` value), discards staging, sets
  `deferred_error = .Queue_Full` and leaves committed scene, C and F untouched.
- **No builders while closing.** Once close is requested or running, `begin_frame`,
  `push_clip`, `pop_clip`, `add_*` and `commit_frame` return `Not_Initialized`; an
  open builder is discarded by `commit_frame`.
- **`raster_bounds`** returns `ok = false` unless the resulting rect is finite
  (`rect_valid`), also for hand-built clips.
- Docs: stale "not yet run" notes in `tests.md` and `raven-quint` paths in
  `design.md` fixed. `ui/review.md` is historical evidence and was not edited.

All 40 Odin tests, the Lean audit and 100 Quint replays passed. Queue saturation and close delivery are covered by the Odin tests.

## Test coverage (design.md list)

| Requirement | Test |
| --- | --- |
| order and clip snapshots after nested pops; touching vs disjoint; empty stays empty | `test_clip_snapshots_after_nested_pops`, `test_touching_disjoint_and_empty_clips` |
| transparent blockers, decoration ignored | `test_pick_order_decoration_and_blockers`, `test_fixture_matrix_matches_independent_sets` |
| shared edges, zero sizes, negative origins and sizes | `test_shared_edges_zero_sizes_and_negative_origins`, `test_negative_sizes_are_rejected` |
| NaN and both infinities in every field; viewport; points | `test_rect_rejects_nonfinite_and_negative`, `test_nonfinite_points_always_miss`, `test_builder_rejects_nonfinite_geometry_in_every_field` |
| overflow and fractional f32 endpoints | `test_overflowed_maximum`, `test_fractional_f32_endpoints`, `test_viewport_must_be_representable` |
| press B, reorder, move out, release over A | `test_press_b_reorder_move_outside_release_over_a` |
| removal, duplicate Down, repeated Cancel, late Up, nonfinite Up | `test_removal_cancels_capture_and_blurs_with_old_ids`, `test_duplicate_down_repeated_cancel_late_up`, `test_nonfinite_events` |
| focus transfer during capture, lost focusability, deactivation with different owners | `test_focus_transfer_during_capture_leaves_capture`, `test_loss_of_focusability_blurs_but_keeps_capture`, `test_deactivate_with_different_owners` |
| growth, allocation failure, invalid push, root pop, unfinished clips, duplicate IDs, rollback/rebuild/teardown | `test_growth_with_many_targets`, `test_allocation_failure_rolls_back_at_every_point`, `test_failed_commit_keeps_committed_scene_under_allocation_failure`, `test_builder_error_matrix_and_rollback`, `test_abort_retains_capacity`, `test_teardown_frees_both_buffers_and_zeroes_owner` |
| two windows, equal numeric IDs | `test_two_windows_with_equal_ids_are_isolated` |
| delivery order, deferral, close | `test_reentrant_changes_are_deferred_in_order`, `test_commit_from_sink_is_deferred`, `test_close_delivers_effects_then_releases` |
| queue saturation, guaranteed close, builders rejected during close, nonfinite raster bounds | `test_saturated_queue_reports_failed_deferred_commit`, `test_close_is_guaranteed_when_queue_is_saturated`, `test_builders_are_rejected_while_close_delivers`, `test_open_builder_is_discarded_when_close_is_requested_from_sink`, `test_raster_bounds_reject_nonfinite_results` |

## Quint model and replay

Fixtures (viewport [0,6]²): A id 1 ordinary [0,4)² focusable; B id 2 overlay [1,5]²
clipped to [2,5]² then [1,4]² (so [2,4]²); blocker ordinary [3,4)². Variants 0..6 as
in the header of `ui/scene.qnt`. The Odin fixtures always add a decoration above all
targets; the model's winner calculation omits it, and `test_fixture_matrix_...` also
compares against a hand-written set table in Odin.

- Model: `hitAt` (chain) drives transitions; `foldHit` (ordered item fold) is used
  only by the invariants, so the two encodings check each other. `tableRule` restates
  every op from the previous state and the input.
- Replay: drives the real builder and dispatch from `op` and `arg` only; the scene
  kind is recovered from the committed commands (`classify`), capture and focus are
  read from the window, and the probe winner from `window_pick`. Every column is
  compared on every row including `init`; each mismatch prints `field X: expected,
  actual` and `q.replay` prints path/step/action. Malformed or missing columns, bad
  arguments and unknown ops fail. A leak or bad free under a tracking allocator
  exits 3. Each trace gets a fresh `Sut`, the window is closed before any nonzero
  exit, and `context.temp_allocator` is freed between traces.
- After `deactivate` the replay first checks that a Down is suppressed, then
  reactivates, matching "subsequent events count as reactivated".
- `commit_dup` builds A twice and requires `Duplicate_Id` from both the second add
  and the commit, with no effects; the comparison then proves nothing changed.
- Not modelled (Odin tests only): nonfinite points, queue deferral, allocation
  failure, ID allocation.

## Lean

`ui/Geometry.lean` proves for integer intervals: closed and half-open intersection
equal conjunction; disjoint, touching, zero-width and inverted cases; inverted
intersection iff disjoint or already empty; nested intersection associativity;
child within parent; two-axis rectangle intersection. Core Lean only (`unfold` and
`omega`). No floating-point claim; f32 behaviour is tested in Odin.
