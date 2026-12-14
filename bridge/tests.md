# Scene projection tests

All 30 Odin tests, the Lean audit and the native demo build passed on macOS.
The live smoke check observed a five-quad initial frame, nine quads after focus
and a dragged card at (375, 262.5) in a completed Metal frame. The test uses
synthetic NSEvents delivered to the demo view.

Run `mise run test:bridge` for the windowless suite and `mise run smoke:bridge` for the live check.

## Regression cases
| Gap in `review.md` | Test (`bridge/bridge_test.odin`) | Asserts |
| --- | --- | --- |
| Focus transfer A to B | `focus_transfers_between_targets` | `Blur(A), Focus(B), Down(B)` in order, focus and capture on B, outline frame has 9 quads |
| `Cancel` before `Blur` on removal of a captured, focused target | `removal_of_captured_focused_target_cancels_before_blur` | `Cancel` then `Blur`, capture and focus cleared |
| Positive non-zero viewport origin | `positive_viewport_origin_keeps_absolute_coordinates` | Absolute quad coordinates, clipping to the viewport at (100, 50) |
| Untouched `dst` tail on success | `success_leaves_destination_tail_untouched` | Sentinel slots after `count` unchanged |
| Hover leaves the card alone | `hover_does_not_move_the_card` | One hover event, no drag, redraw or card displacement |
| Rollback of the card state (Finding 4) | `rejected_viewport_leaves_card_state_untouched` | For `+Inf`, `1e40`, NaN and -5: `Bad_View`, `card_placed` false, then a valid build places the default card |

`command_quad` is private. The suite exercises its behavior through projection.

## Tests present

Contract tests are in `bridge/bridge_test.odin`. They were ported from the design acceptance table. I read them against `bridge.odin`, `design.md` and the `ui` geometry API, and found no inconsistencies.

| Area | Tests |
| --- | --- |
| Nested clip and paint order | `nested_clip_and_paint_order`, `translucent_overlap_order_is_preserved` |
| Closed edges, empties, invalid colors | `touching_clips_and_zero_width_have_no_fill_but_closed_hits` |
| f32 endpoints | `f32_endpoints_collapse_and_reconstruct`, `overflow_is_clipped_to_a_finite_edge`, `negative_clip_minimum_is_clamped_first`, `pixel_boxes_at_two_scales` |
| Lifetimes | `short_output_writes_nothing`, `empty_and_closed_windows`, `quads_outlive_buffer_reuse_and_close` |
| Rollback | `rejected_builds_leave_the_committed_scene` |
| Interaction | the `press_*`, `drag_*`, `reorder_*`, `removal_*`, `deactivation_*`, `blocker_*`, `decoration_*`, `nonfinite_*` and `tracking_*` tests, plus `frame_projects_in_paint_order_and_close_balances` |

## Added in this pass: `bridge/boundary_test.odin`

- **`exact_fit_boundary_and_color_limits`:**
  - Colors with components at 0 and 1 are kept.
  - Alpha `1e-30` is kept.
  - Alpha 0 and a component just above 1 are dropped.
  - A destination of exactly the survivor count succeeds, and one slot fewer gives `Short_Output`.
- **`zero_extents_and_edge_touching_collapse`:**
  - Zero width and zero height are dropped.
  - Fills that touch the root clip's high edge or the clamped low edge are dropped.
- **`differential_against_f64_oracle`:**
  - 20 rounds of pseudo-random nested clips and fills on a quarter-point grid, with a fixed seed and unique colors.
  - Each result is compared with an independent oracle that widens the committed f32 endpoints to f64 and clips there.
  - It checks the survivor set, the order, the exact endpoints and the colors.
