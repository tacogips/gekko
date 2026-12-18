# GPU paths: test status

Package `gekko_paths`, macOS Apple Silicon, Odin dev-2026-12. Nothing outside `paths/`
was edited; generated artifacts stay under `.raven/`.

## Honest run status

In this session the shell refused `odin` and `.raven/raven` (approval required, no
approval available). **I ran no tests myself.** The evidence below is the coordinator's
log `.raven/isolated-paths-suite2.log` (timestamp 21:42, after the last edit to the
existing sources at 21:41):

* Before round 2 (`.raven/paths-area.log`, `.raven/paths-review-tests.log`): Lean audit ok
  (69 declarations, 64 theorems) and 42 of 42 tests passed, including `area_test.odin`
  and every GPU readback at four scales, with 1,000 encodes and 4.0e9 sample work.
* `dash_curve_and_dots@2x` passes through the production dashed tangent half-tolerance
  and the existing boundary mask. There is no `DASH_DRIFT` mask, `phase_shift` argument or
  `oracle_mark_differences`.

**Round 2 is not covered by any log.** I again could not run `odin` or `.raven/raven`.
New tests: `extreme_round_width_is_limited_without_overflow`, `charge_is_overflow_safe`,
`dash_on_run_ending_exactly_at_seam`, `nonfinite_and_smooth_corner_regressions`,
`arrow_oracle_detects_double_blend_and_omission` (new fixture `arrow_wide_single_alpha`)
and `validate_draws_rejects_out_of_range_scale_when_empty`: 48 tests expected in total.

## Coverage by requirement

| Requirement | Tests |
| --- | --- |
| Differential, CPU oracle vs real Metal at 1x, 2x, 1.25x, unequal scale 31x26 | `readback_fills`, `readback_strokes`, `readback_dashes`, `readback_clip_and_order` (`gpu_test.odin`, oracle in `oracle_test.odin`, which shares no production helper) |
| Clip and draw order, no double blend inside one path | `readback_clip_and_order`, `quad_path_quad_on_one_encoder` |
| Differential on prepared geometry (new) | `area_test.odin`: closed-form edge area for rectangles at 1x/2x/1.25x with winding sign flip, cubic circle area within 1 percent, determinism, fill rule not baked into edges, exact edge shift under integer translation |
| Dash accuracy | `dash_drift_test.odin` |
| Boundary | `limits_at_and_over`, `invalid_*`, `bands_partial_last_and_row_mapping`, `edges_beyond_the_right_clip_are_kept`, `fractional_and_unequal_scales`, degenerate and cusp tests |
| Allocation | `allocator_failure_unwinds_without_leaks`, `every_error_path_frees_everything`, `prepare_allocator_failure_has_no_leaks`, `repeated_encoding_allocates_nothing` |
| Integration, atomic rejection, lifecycle | `rejection_leaves_descriptor_and_stream_untouched`, `nil_encoder_rolls_back_descriptor`, `empty_draw_slice_still_clears`, `lifecycle_and_double_destroy`, `metal_creation_failures_unwind`, `inputs_may_change_and_owners_may_be_released_before_completion`, `shader_source_matches_host_layout` |

## Known limitations

* GPU fixtures compare against a 3x3 tolerance mask around partially covered soft edges
  (`SOFT_TOL`); they are not bit exact. Single-alpha blending for translucent soft
  strokes is guarded at `EXACT_TOL` by the wide arrow fixture and its mutation test.
* Prepare and encode are not locked, so no concurrency test exists.
* Elliptical arcs, gradients and arbitrary clip paths are unsupported and untested.
* `area_test.odin` assumes `Geometry.edges` keeps path direction as
  `{x0, y0, x1, y1}` and keeps edge order stable under translation. If either assumption
  is wrong the test fails, and the test, not the geometry, should then be revisited.

## Commands for the coordinator (foreground, checkout root)

```
.raven/raven lean prove paths/Geometry.lean      # log: .raven/paths-proof.log
odin test paths -vet -out:.raven/paths-tests     # log: .raven/paths-tests.log
```

A pass needs "All tests were successful" with 48 tests (42 plus the six new ones; the
wide arrow adds a fixture, not a test) and no `readback_*` failure.

## Round 2 test step status

Not executed. The shell denied `odin test` and `.raven/raven lean prove` (approval
required), so no result exists for either. This was an audit by reading only.

* `dash_on_run_ending_exactly_at_seam`: the expected 36 edges is correct for this
  fixture. A rect costs 4, the default miter join 4 (a 90 degree corner is within
  `miter_limit` 4) and a square cap 4, so 4 rects + 3 joins + 2 caps = 16 + 12 + 8. The
  full-loop case compares against the plain stroke, so it needs no hand count.
* The new Lean theorems are all linear `omega` arithmetic or closed `decide` goals.
  `aggregate_work_fits` (2^57 < 2^64) is the one to check first if `decide` is slow;
  `by norm_num` is the fallback.
* Still unverified: the Odin compile under `-vet`, the 48 test count and every
  `readback_*` GPU test.
