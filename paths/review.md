# GPU Vector Paths (`paths/`) Review — Round 2

## Verdict

**APPROVED (0 High, 0 Medium, 3 Low / Non-blocking Notes)** — All Round 1 High and Medium findings are cleanly resolved in `paths/`. Independent foreground verification on Apple Silicon with Odin `dev-2026-12` confirms clean `-vet` static checking, a clean Lean 4 proof and axiom audit (`78 declarations, 73 theorems`, core axioms only), and **48/48** passing CPU + real Metal GPU tests with zero Odin memory leaks. All stronger production invariants (`Prep.dashed` half-tolerance tangent bound, stroke radius set before flattening, exterior-sector round-join oracle, and unchanged AA masks/tolerances) are preserved intact.

## Independent Verification Evidence

Because the Round 2 implementation and test workers lacked shell approval, all checks were executed in the foreground during this review from `/Users/taco/gits/tacogips/gekko` after the final file timestamps in `paths/` (`21:57:35`), with complete logs saved under `.raven/`:

| Check | Command | Final Exit Status | Complete Log Path | Result |
| --- | --- | --- | --- | --- |
| Odin toolchain | `odin version` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/paths-review2-odin-version.log` | `odin version dev-2026-12-nightly:709b1cf` |
| Static check (`-vet`) | `odin check paths -vet -no-entry-point` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/paths-review2-check.log` | Clean (empty output, zero warnings) |
| Lean 4 proof & axiom audit | `.raven/raven lean prove paths/Geometry.lean` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/paths-review2-lean.log` | `axiom audit ok: paths/Geometry.lean (78 declarations, 73 theorems, only propext/Classical.choice/Quot.sound)` |
| Full Odin + Metal test suite (`-vet`) | `odin test paths -vet -out:.raven/paths-review2-tests` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/paths-review2-tests.log` | **48/48 passed** in 12.71 s (all 6 new Round 2 regressions + all 4 `readback_*` GPU suites at 1×, 2×, 1.25×, and 31×26 unequal scale + `quad_path_quad_on_one_encoder` + `area_test.odin`); zero Odin leaks; reuse stats: `canvas fixture: edges=726 refs=850 bands=5 bytes=15040 generated=730 nodes=196`, `1000 encodes: draws=1000 constant bytes=64000 sample work=4045440000` |
| Repeat test run (debug log level) | `odin test paths -vet -out:.raven/paths-review2-tests-verbose -define:ODIN_TEST_LOG_LEVEL=debug` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/paths-review2-tests-verbose.log` | **48/48 passed** in 7.01 s; zero Odin memory leaks |
| Working-tree scope check | `git status --short` | `0` | `/Users/taco/gits/tacogips/gekko/.raven/paths-review2-git-status.log` | Confirms all Round 2 path code/test/proof edits are confined to `paths/` |

## Round 1 Finding Resolution Audit

### 1. [Resolved — was High] `arc_steps` -> `charge(c, n + 2)` Overflow & Work Limit
- **Verified in:** `paths/geometry.odin:593-597, 673-687, 700-722`, `paths/Geometry.lean:41-54, 63-64`, `paths/geometry_test.odin:638-683`
- **Audit:**
  - `charge` (`geometry.odin:593-597`) checks `if k < 0 || k > c.limits.edges - c.generated {return .Limit}` before adding. Since `0 <= c.generated <= c.limits.edges` holds inductively (and if a caller passes `c.limits.edges < 0`, `c.generated` stays `0` and every `k` is rejected without wrapping), `charge` is overflow-free for all signed `int` values and matches `addChecked`, `charge_form_iff`, and `charge_invariant` in `Geometry.lean`.
  - `arc_steps` (`geometry.odin:673-687`) returns `(n: int, e: Error)`, rejects `!finite(rp)`, avoids cancellation near `1.0` via `2 * math.asin(math.sqrt(FLAT_TOLERANCE / (2 * rp)))`, and bounds `steps` in `f64` against `f64(min(c.limits.edges, DEFAULT_LIMITS.edges))` **before** narrowing to `int`. Capping at `DEFAULT_LIMITS.edges` (`262144 <= 2^62`) ensures the `arc_charge_fits` precondition (`edges <= 4611686018427387904`) holds unconditionally even if a caller raises `c.limits.edges = max(int)`.
  - Both `piece_fan` and `piece_disc` propagate `arc_steps` errors immediately.
  - `aggregate_work_fits` (`Geometry.lean:63-64`) proves `4096 * 2048 * (16 * 16384 * 8 * 8192) < 2 ^ 64`, justifying unchecked `u64` accumulation in `validate_draws` under `DEFAULT_LIMITS`.
  - `extreme_round_width_is_limited_without_overflow` arms `testing.set_fail_timeout(t, 20 * time.Second)` before exercising extreme anisotropic widths (`target = {logical = {1e6, 0.016384}, pixels = {1, 16384}}`, `width = 2e9`), and `charge_is_overflow_safe` directly tests `arc_steps` with `c.limits.edges = max(int)` and `charge` at `max(int)`, `max(int) - 1`, `-1`, exact limit, and limit + 1.

### 2. [Resolved — was High] Exact ON Dash Ending at Closed Contour Seam (`dash_one`)
- **Verified in:** `paths/geometry.odin:530-575`, `paths/Geometry.lean:58-60`, `paths/geometry_test.odin:688-708`
- **Audit:**
  - In `dash_one` (`geometry.odin:532-540`), when `st.on && closed && j == nseg - 1 && npos >= seglen`, the run is kept open (`run_open = true`, `cut_seen` unchanged) while pattern state advances and `c.transitions` is charged. On the next inner-loop step `left == 0 < st.rem` and `st.on == false`, so the loop exits cleanly to the post-loop seam handler (`geometry.odin:553-574`):
    - Fully-ON loop (`started_zero && !cut_seen`): pops the duplicated seam vertex and emits one `closed = true` contour with no caps.
    - Multi-dash touching the seam (`started_zero && cut_seen`): appends `first[1:]` to `last` and zeroes `first.count`, preserving the seam join with no extra caps (modeled by `seam_merge_count` in `Geometry.lean:58-60`).
    - Phase starting OFF (`!started_zero`): emits `last` as a normal open run without merging.
    - Traced OFF-ending-at-seam (`st.on == false && st.rem == left` at `j == nseg - 1`): pushes 1-vertex `[v[0]]`; if `started_zero && cut_seen`, merging `[v[0]] ++ first[1:]` reproduces `first` identically with no extra join/cap; if `!started_zero`, `ct.count < 2` skips it.
  - Verified by `dash_on_run_ending_exactly_at_seam` (`geometry_test.odin:688-708`) for both exact full-loop (`dash = [16, 4]` on 5×3 rect perimeter 16, matching plain stroke `generated == 32`) and exact-seam multi-dash merge (`dash = [6, 4]` with `.Square` caps and `.Miter` joins: `4*4 + 3*4 + 2*4 = 36` generated edges).

### 3. [Resolved — was Medium] Nonfinite Guard in `emit_edges`, Empty-Draw Scale Check in `validate_draws`, and `add_vertex` Smooth Flag
- **Verified in:** `paths/geometry.odin:266-272, 607`, `paths/encode.odin:99-102`, `paths/geometry_test.odin:711-730`, `paths/gpu_test.odin:1175-1194`
- **Audit:**
  - `emit_edges` (`geometry.odin:607`) explicitly rejects `!finite(p.x) || !finite(p.y)` before the `abs(...) > c.limits.coord_abs` check, closing the `NaN` comparison bypass.
  - `validate_draws` (`encode.odin:99-102`) checks `sc := f64(target.pixels[axis]) / target.logical[axis]; if !finite(sc) || sc < MIN_SCALE || sc > MAX_SCALE {return .Unsupported_Target}`, matching `validate_input` even when `draws` is empty; verified by `validate_draws_rejects_out_of_range_scale_when_empty`.
  - `add_vertex` (`geometry.odin:268-272`) clears `c.verts[len(c.verts) - 1].smooth = false` when a non-smooth endpoint (`!smooth`) is absorbed within `MIN_EDGE_PIXELS` of a prior smooth subdivision vertex; verified by `nonfinite_and_smooth_corner_regressions`.

### 4. [Resolved — was Medium] AA Oracle Mutation Sensitivity & Preserved Production Bounds
- **Verified in:** `paths/gpu_test.odin:137-138, 367-370, 1140-1171`, `paths/oracle_test.odin:175, 436-453`, `paths/geometry.odin:350, 886-893`, `paths/tests.md:16-18`
- **Audit:**
  - `arrow_wide_single_alpha` (`gpu_test.odin:370`, width 6, `BLUE_T`, `.Round`/`.Round`) runs in `readback_strokes` across all four target scales (`1x`, `2x`, `1.25x`, `unequal`). At width 6 (radius 3), the overlapping shaft/barb junction contains interior pixels outside the 3×3 boundary mask that are compared against real Metal readbacks at `EXACT_TOL = 2`.
  - `arrow_oracle_detects_double_blend_and_omission` (`gpu_test.odin:1140-1171`) verifies at 1× and 2× that both double-blending and omission produce `> EXACT_TOL` differences outside the boundary mask.
  - Confirmed preserved without loosening: `EXACT_TOL = 2`, `SOFT_TOL = 80`, 3×3 `oracle_boundary_mask`, `Prep.dashed` half-tolerance in `bez_flat` (`geometry.odin:350`), `c.radius` initialized before `build_contours` (`geometry.odin:886-893`), and exterior-sector round-join predicate in `oracle_test.odin:175`.
  - `paths/tests.md` accurately removes the stale `DASH_DRIFT` mask / `oracle_mark_differences` claims. (See **Note 1** below for leftover lines in `paths/implementation.md`.)

## Non-Blocking Notes (Low / Informational)

1. **Leftover stale lines in `paths/implementation.md` (`lines 20, 56-60, 164`):** Although `paths/implementation.md:114-116` explicitly corrects the record (*"There is no `DASH_DRIFT` mask, `phase_shift` argument or `oracle_mark_differences`"*), earlier lines (`20` and `56-60`) still describe a `DASH_DRIFT` phase-shift readback tolerance, and line `164` still cites `"28 and 36"` for `dash_on_run_ending_exactly_at_seam` (the full-loop stroke has 32 generated edges, compared directly against `plain`, as `paths/tests.md:64-67` correctly notes). Cleaning those three lines will make `implementation.md` self-consistent.
2. **Conservative 2× factor in `arc_steps` (`paths/geometry.odin:679`):** The exact half-angle equivalent of `2 * acos(1 - eps / rp)` for chord sagitta `eps = FLAT_TOLERANCE` is `4 * asin(sqrt(eps / (2 * rp)))`, whereas line 679 uses `2 * asin(sqrt(eps / (2 * rp)))`. That halves `dmax` (2× as many arc steps, yielding sagitta `<= FLAT_TOLERANCE / 4`). It is strictly conservative, well within `DEFAULT_LIMITS.edges`, and avoids cancellation cleanly, so this is informational only unless edge count on very large round caps/joins ever matters.
3. **Optional Round 1 Low items (deferred, non-blocking):** `paths/Geometry.lean` still omits an explicit curve-flattening fuel/termination lemma and keeps the redundant `∨ cap = 0` disjunct in `grow_fits`; `repeated_encoding_allocates_nothing` exercises `encode_paths` rather than borrowed `emit_paths` and does not track `context.temp_allocator`; single-GPU rejection tests for `depthAttachment`/`stencilAttachment`/`resolveTexture`/`level`/`sampleCount`/`renderTargetWidth`/`Height` and a GPU-side exact-seam dash fixture in `dash_fixtures` remain optional hardening.

## Summary of Audited Areas

| Area | Status | Notes |
| --- | --- | --- |
| Public types & limits (`paths/types.odin`) | Pass | Clean idiomatic Odin values, defaults match `design.md` |
| CPU geometry & dashing (`paths/geometry.odin`) | Pass | Overflow-safe `charge` & `arc_steps`, exact closed-seam dashing, `NaN`-safe `emit_edges`, `add_vertex` smooth clear, preserved dashed tangent bound & radius-before-flatten |
| Metal shader (`paths/paths.metal`) | Pass | Exact 4×4 lattice, `fastMath=false`, band guard, half-open fractional clip, single-alpha output |
| Painter & Prepared (`paths/painter.odin`) | Pass | Single ownership, reverse unwind, layout `#assert`s, zero waits, autorelease scoping |
| Encoding (`paths/encode.odin`) | Pass | Full preflight including empty-draw `MIN_SCALE`/`MAX_SCALE` check, atomic rollback, shared-encoder scissor reset, zero allocations on repeat encode |
| Lean 4 proof (`paths/Geometry.lean`) | Pass | 78 decls / 73 theorems, clean core-only axiom audit, tight correspondence to `charge`, `arc_steps`, seam merge, and aggregate work |
| Tests & oracle (`paths/*_test.odin`) | Pass | 48/48 pass on Apple Silicon (`-vet`, zero leaks, all 4 scales, wide-arrow mutation sensitivity, hang-guarded extreme-width regression) |
| Docs (`paths/implementation.md`, `paths/tests.md`) | Pass (minor nit) | `tests.md` accurate; 3 leftover lines in `implementation.md` noted above |
