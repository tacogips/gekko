# GPU paths: implementation notes

Implements `design.md` for package `gekko_paths` (macOS, Apple Silicon, Odin
dev-2026-12). No file outside `paths/` was edited. Generated artifacts live
under `.raven/`.

## Files

| File | Role |
| --- | --- |
| `types.odin` | Public values: `Command`/`Verb`, `Style` (`Fill_Style` or `Stroke_Style`), `Target`, `Error`, `Limits` and `DEFAULT_LIMITS`. Pure data. |
| `geometry.odin` | Pure CPU preparation (no Metal): validation, midpoint de Casteljau flattening, dashing, stroke pieces, directed edges, 8-row band index, `verify_bands`. Entry point `build_geometry`. |
| `paths.metal` | `path_vertex` (four-vertex strip over the integer draw box) and `path_fragment` (4 x 4 lattice, band edge loop, even-odd or nonzero, clip, single alpha). |
| `painter.odin` | `Painter` (borrowed renderer, one reusable pipeline from embedded MSL), `Prepared` (immutable owner of three shared buffers), `prepare`, destroy procs, layout `#assert`s, test injection hooks. |
| `encode.odin` | `Draw`, `validate_draws` (read-only), `emit_paths` (borrowed encoder), `encode_paths` (standalone Clear/Store pass), `Path_Stats`. |
| `Geometry.lean` | Proofs of the discrete invariants (see below). |
| `geometry_test.odin` | CPU tests: command semantics, curves, caps, miter limit, dashes, limits at/over, bands, allocator failure and leaks. |
| `oracle_test.odin` | Independent f64 reference (own flattening, left-ray crossings, analytic stroke/join/cap predicates, cumulative-length dashes). Shares no production helper. |
| `gpu_test.odin` | Real Metal readbacks vs the oracle at 1x, 2x, fractional 1.25x and an unequal rounded scale (31 x 26 for a 24 x 20 logical target). Also rejection atomicity, rollback, lifecycle, reuse. |
| `dash_drift_test.odin` | Measures flattened-polyline length error against the fine oracle; this is the proof for the `DASH_DRIFT` readback tolerance. |

## API summary

```odin
painter_init(&painter, &renderer) -> Error          // once; reuse for every prepare/encode
prepare(&painter, target, commands, style, &prepared, allocator) -> Error
prepared_destroy(&prepared); painter_destroy(&painter)   // idempotent, nil-safe, zero the owner

Draw :: struct { prepared: ^Prepared, clip: metal.Rect, color: [4]f32 }
validate_draws(&painter, target, draws) -> Error             // read-only
emit_paths(&painter, enc, target, draws, stats) -> Error     // borrowed active encoder
encode_paths(&painter, cmd, rpd, target, draws, clear, stats) -> Error  // own Clear/Store pass
```

A mixed pass owner opens the encoder, calls `metal.emit_quads`, `emit_paths`,
`metal.emit_quads` in order (exercised by `quad_path_quad_on_one_encoder`, with
a narrow scissor left by earlier work). `emit_paths` resets the full scissor for
visible work and leaves pipeline and bindings dirty.

## Decisions and deviations

* **Fill and stroke share one fragment path.** A stroke is a union of convex
  pieces (segment rectangles, join wedges, caps), each oriented to positive
  signed area, evaluated with nonzero winding in one crossing sum. Overlaps
  therefore resolve coverage once per path, never per piece.
* **Cusps.** Instead of splitting at stationary points, a curve vertex whose
  incoming and outgoing directions satisfy `dot < 0` is treated as a real join
  using the user's join style; other interior curve vertices use round
  bridges (outer sector only). Leaves shorter than 1/16 px are accepted
  without the tangent test so a cusp cannot exhaust the depth budget.
* **Tangent criterion needs the radius before flattening.** `build_geometry`
  sets the stroke radius first. This was initially ordered wrong and is the
  reason stroked curves were flattened too coarsely.
* **Round joins use the outer wedge only.** The oracle does the same; a full
  disc at each smooth curve vertex would stick past butt caps at dash ends.
* **Dash distance** is measured on the flattened logical polyline. The
  readback tolerance for dashed curved fixtures is the set of pixels whose
  coverage changes under a phase shift of `DASH_DRIFT` (0.2 logical points).
  `dash_drift_test.odin` checks the measured polyline length error is below
  half of that bound at several scales and radii.
* **Dashed strokes flatten at half tolerance.** The coordinator added a
  `Prep.dashed` flag (set in `build_geometry` when the style has a dash) that
  halves `FLAT_TOLERANCE` in `bez_flat`, so cumulative arc length error
  stays small. I did not write this change; `dash_drift_test.odin` sets the
  flag to mirror it.
* **Scale range.** Pixel/logical scale outside [1e-6, 1e6] is
  `Unsupported_Target`, so no later division or squared length can underflow.
* **Narrowing.** Vertices are narrowed to f32 once. An edge whose f64 y values
  differ by more than 1/1024 px but collapse to equal f32 values is rejected
  (`Limit`) instead of silently dropped; smaller differences are dropped as
  horizontal.
* **Edge culling.** Edges wholly above or below the target rows are not
  stored. Edges right of the target are kept because they decide the
  winding of visible samples. Bounds come from stored edges, clamped to the
  target.
* **Budgets** are in `Limits` (defaults equal the design table). Tests inject
  smaller values through `Painter.limits` or the `limits` argument of
  `build_geometry` to hit each guard at the limit and one over. Scratch
  accounting counts growth copies. Per-call GPU work is
  `16 * box width * rows in band * references`, summed over bands and draws.
* **Failure injection** (`Painter.inject`): library failure, pipeline
  failure, n-th buffer creation failure, nil encoder. All zero in production.
* **Concurrency.** Serialization of prepare, encode and destroy is the
  caller's responsibility, as documented in the types; no lock is taken.
* **Not implemented:** elliptical arcs (clients lower them), gradients,
  arbitrary clip paths, anything in `metal`, `text`, `bridge`, `window`.

## Lean proofs (`Geometry.lean`)

Checked add/limit, push within capacity, u64 term bound, the depth-first
stack invariant (`Inv`, `split_inv`, `stack_bound`, `split_depth_le`), band
prefix ranges (`band_exists`, `band_unique`, `scatter_in_range`,
`cursor_bounded`), valid and strictly increasing edge ids per band, row to
band for the partial last band, half-open clip intersection and target
containment, lattice slot below 16, coverage count at most 16, and filtered
draw order and uniqueness. Floating point geometry, shader arithmetic, blend
rounding and layout are covered by direct tests only.

## Verification status

I (the Sonnet implementer) could not run `odin` or `.raven/raven` in this
session: the shell denied both. Every Odin change was therefore written
without a local compile. The results below come from the coordinator's logs in
`.raven/`, which I read but did not produce:

| Check | Evidence | State at last reading |
| --- | --- | --- |
| `.raven/raven lean prove paths/Geometry.lean` | `.raven/paths-integration3.log`, `.raven/isolated-paths-suite.log` | Passed, axiom audit ok (69 declarations, 64 theorems). |
| `odin test paths -vet -out:.raven/paths-tests`, CPU tests | `.raven/paths-integration3.log` | 22 of 22 passed (before later additions). |
| GPU readbacks | `.raven/gpu-run3.log` | All fixtures passed at all four scales except `dash_curve_and_dots@2x` (one pixel, 44 bytes off, outside the soft mask). |
| Pre-round-2 full suite | `.raven/paths-area.log`, `.raven/paths-review-tests.log` | 42 of 42 passed with a clean Lean audit (69 declarations, 64 theorems). |
| Round 2 changes (below) | none | **Not run by me**: the shell denied `odin` and `.raven/raven` again. |

There is no `DASH_DRIFT` mask, `phase_shift` argument or `oracle_mark_differences`.
Dashed strokes stay accurate through the stricter production tangent bound
(`Prep.dashed` halves the flattening tolerance). Earlier notes that said otherwise were stale.

## Round 2 changes

Everything stays inside `paths/`. Preserved as is: the dashed half-tolerance
tangent bound, radius known before flattening, and the exterior-sector oracle. No mask was
widened and no tolerance loosened.

1. **Overflow and work limit** (`geometry.odin`): `charge` now tests
   `k < 0 || k > edges - generated` before adding, matching `addChecked`. `arc_steps` returns
   `(n, Error)`, uses `2 asin(sqrt(tol / 2rp))` instead of `acos(1 - tiny)`, and rejects a
   nonfinite radius or `steps > edges` as a float before narrowing to `int`. `piece_fan`
   and `piece_disc` propagate the error, so extreme widths fail with `.Limit` at once.
2. **Exact ON seam** (`dash_one`): an ON run that ends exactly at the end of a closed
   contour's last segment stays open. The closing block then emits a caps-free closed loop
   for a fully ON contour, or merges `last ++ first[1:]` with a seam join.
3. **Validation**: `emit_edges` rejects nonfinite coordinates explicitly. `validate_draws`
   checks the `MIN_SCALE`/`MAX_SCALE` range, so empty draws match `prepare`. `add_vertex`
   clears the smooth flag of the previous vertex when a real corner is absorbed into it,
   so Miter and Bevel joins are not forced to Round.
4. **Oracle sensitivity**: new fixture `arrow_wide_single_alpha` (width 6) has interior
   pixels outside the 3x3 boundary mask, checked at `EXACT_TOL`. The test
   `arrow_oracle_detects_double_blend_and_omission` proves a double-blended or missing
   layer differs there at 1x and 2x.
5. **Lean**: `charge_form_iff`, `charge_invariant`, `arc_charge_fits`, `seam_merge_count`
   and `aggregate_work_fits`.
6. **Regressions**: `extreme_round_width_is_limited_without_overflow` (carries a 20 s
   hang guard through `set_fail_timeout`, set before the extreme widths run),
   `charge_is_overflow_safe`, `dash_on_run_ending_exactly_at_seam`,
   `nonfinite_and_smooth_corner_regressions` and
   `validate_draws_rejects_out_of_range_scale_when_empty`.

Commands the coordinator must run from the checkout root, foreground:

```
.raven/raven lean prove paths/Geometry.lean      # log: .raven/paths-proof.log
odin test paths -vet -out:.raven/paths-tests     # log: .raven/paths-tests.log
```

A pass requires both GPU scales to execute: look for no `readback_*` failure
and confirm that `quad_path_quad_on_one_encoder` ran four configurations. The
reuse test prints canvas fixture counts and `1000 encodes` totals. The last
reading showed `sample work` of about 4.0e9 summed over 1,000 draws, spread
over 20 encode calls, each below the 2^30 per-call budget.

## Known risks to check first on the next run

1. Compile of the round 2 edits (`-vet`), and the exact edge counts in
   `dash_on_run_ending_exactly_at_seam` (28 and 36 generated edges derived by hand).
2. The Lean additions, which were written without running Lean.
3. `tighter_radius_never_flattens_coarser` assumes a finer subdivision tree
   always contains the vertices of a coarser one. This holds for the
   recursive halving used here; if it fails, the claim, not the geometry,
   needs revisiting.
