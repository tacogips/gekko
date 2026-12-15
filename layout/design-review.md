# Layout Design Review (Re-Review)

**Verdict: APPROVED (`approved: true`) — ready for implementation.**

The revised `layout/design.md` resolves all six blocking findings from the initial review cleanly and without introducing new contradictions, overflow hazards, parity mismatches, or toolchain traps.

---

## Verification of Prior Required Repairs

1. **Exact rational water-filling, probe bounds, Lean proofs, and generic oracle (`design.md:74-80, 84, 109, 124`) — RESOLVED**
   - Adopted exact rational water-filling with grid denominator `D = 2^16`, upper-mid binary search on `[0, D * T]` (at most 49 probes; `D * T <= 2^48`), early exit when the running sum exceeds `q * T` (keeping each capped term `<= 2^48`, crossing sum `<= 2^49`, and `p * w_i < 2^56`, all safely within `i64`).
   - Breakpoint separation `1 / 255^2 > 1 / 2^16` guarantees at most one distinct rational breakpoint `c_j / w_j` in `(u/D, (u+1)/D)`; cross-multiplication and exact tie inclusion select `{i : c_i / w_i <= t*}` with `W > 0` guaranteed whenever `T < sum(c_i)`.
   - Prefix differences `floor(R * (P + w_i) / W) - floor(R * P / W)` telescope to `R`, stay within `i64` (`R * (P + w_i) < 2^56`), and satisfy `<= ceil(t * w_i) <= c_i`.
   - The independent Python `Fraction` iterative-saturation oracle (`design.md:124`) produces mathematically identical saturated sets and identical cumulative floored-difference shares (since integral saturated shares factor out of `floor`), including the `[100, 200]` / `[1000, 10]` / `T = 15 -> [5, 10]` witness, `T = 14`, `T = 16`, ties, exact grid breakpoints, and `[0, 0, 1]`.

2. **Emaki `1e7` / `2^23` scale-1 vs scale-2 bounds and tiny-positive boundary (`design.md:90-96`) — RESOLVED**
   - Explicitly bounds exact Emaki parity through `1e7` at `1x`, and `2^23` (`8,388,608`) points at `2x`, testing `2^23`, one pixel beyond, and `1e7` on each axis (with the latter two failing with `Precision_Range` and preserving prior publication).
   - Explicitly specifies the sub-half-tick boundary (`0 < dim < 1/512 -> 0` ticks vs `dim == 1/512 -> 1` tick; `1e-6 x 720` raw vs quantized `canvas_valid` divergence) and adds the `61/62` and `75/76` visibility thresholds alongside `63/64`, `71/72`, and `81/82`.
   - Bukko's `MAX_WINDOW = 2^20` passes at both `1x` and `2x`, and all Bukko width/height/clip/classification thresholds (`243/244`, `401/402`, `479/480`, `1, 43-45, 87-89, 155-157`, count fallthrough to toolbar) match `.raven/layout-reference/bukko/odin/library_window/controller/layout.odin`.

3. **Validation rules, error taxonomy, precedence, and Builder-vs-`update` boundary (`design.md:48-59`) — RESOLVED**
   - `raw min <= max` (`Reversed_Limits`) is gated strictly on `has_max == true`.
   - Complete error code set is frozen (`None`, `Node_Limit`, `Builder_Capacity`, `Invalid_Publication`, `Invalid_Primary_Axis`, `Invalid_Scale`, `Nonfinite`, `Negative_Extent`, `Numeric_Range`, `Invalid_Viewport`, `Empty_Tree`, `Work_Capacity`, `Output_Capacity`, `Invalid_Tag`, `Invalid_Root`, `Invalid_Parent`, `Leaf_Parent`, `Reversed_Limits`, `Incompatible_Option`, `Precision_Range`).
   - Strict unused-field defaults (`0` for `explicit_size` on `Auto`, `0` for `max` when `!has_max`, `Start` and zero insets/gap/wrap on leaves, zero intrinsic on containers) are checked after raw numeric validation, with deterministic fault precedence across steps 1–6.
   - `Builder.append` checks `Node_Limit` (65,535) before `Builder_Capacity`, then step 3 structural checks only, deferring remaining checks to `update`; `finish` performs no validation. Zero viewport width/height and root styling permissions/constraints are explicit.

4. **Pass 1 / Pass 3 explicit containers, empty-container `inner_start`, and `Result` schema (`design.md:29-36, 67-70, 123`) — RESOLVED**
   - `Explicit` nodes directly clamp their explicit border size in Pass 1 and Pass 3 without aggregating children or adding insets (while still measuring descendants and retaining line maxima in Pass 3 for wrapping-row alignment); `Auto` nodes check `content + insets <= 2^32` ticks before clamping.
   - Empty containers compute no `inner_start` and incur no `inner_start` range error; only placed node border edges (including zero-size boxes) are range-checked.
   - `Result` fields and types (`measured: [2]i64`, `logical: Tick_Rect`, `snapped: Rect`, `line: int`) and `Result.line` semantics (`0` for root and all children of non-wrapping parents; `0..line_count-1` for children of wrapping parents) are frozen.

5. **Toolchain and check-harness feasibility (`design.md:112, 116, 120, 123`) — RESOLVED**
   - Specifies `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` as a compile-time `#config` flag for `-o:none` and `-o:speed`.
   - Uses separate `layout/directed.qnt` and `layout/random.qnt` files matching pinned `vendor/raven/cli/quint.odin` (no `--main` forwarding) and `quint-odin`'s strict `Driver` / `itf.odin` / `json_strict.odin` decoder.
   - Routes `.raven/raven` and `lean --run` through `mise exec --` (or resolved mise `PATH`) and specifies `Int.ediv (scale * t + 128) 256` in Lean matched by negative-remainder floor correction in Odin, verified on negative ties (`-129/-128/-127` at `1x`, `-65/-64/-63` at `2x`).

6. **Exact `deps.py` closure and `try/finally` temp-dir cleanup (`design.md:120, 122`) — RESOLVED**
   - Requires exact repository closure `{layout}` for `layout` and exact equality with `{layout, <scene_pkg>, ui}` for the external scene consumer.
   - Resolves `root=$(python3 -B scripts/odin_paths.py)` before any `HOME` change, isolates `TMPDIR`/`TMP`/`TEMP` in `$root/run.XXXXXXXX`, cleans only that directory in `try/finally`, preserves `.raven/<unique-run-dir>` evidence, and atomically publishes the closed complete log path and aggregate exit status in `.raven/layout-check.log`.

---

## Audit Summary Across Dimensions

- **Parity:** Emaki, Bukko, and `ui` scene symbols (`window_init`, `begin_frame`, `push_clip`, `pop_clip`, `add_target`, `commit_frame`, `window_commands`, `raster_bounds`, `window_pick`, `window_close`, `ui.Rect` field order) match the frozen references and `ui/{geometry,scene,input}.odin`.
- **Feasibility & Bounds:** Single `[]Work` slot per node holds tree links, measurements, line-head aggregates, saturation flags, and candidate outputs in `O(n)` time, `O(n)` caller space, and `O(1)` stack with no per-node heap. All `i64` intermediates remain bounded well below `2^63 - 1`, and `<= 2^24` pixel coordinates guarantee exact `f32` endpoint reconstruction in `ui.Rect`.
- **Ownership & Atomicity:** Caller-owned disjoint backing storage, single-writer discipline, scratch-only staging, copy-then-publish length update, and scene-level staging preserve previous publications on every failure.
- **Checkable Invariants:** Lean proofs, executable vector replay, directed/random Rust Quint ITF replay, generic Python `Fraction` oracle, dual client references, scene hit/paint agreement, allocation-counter instrumentation, and post-baseline semantic mutation controls form a complete, fail-closed verification chain.

## Non-Blocking Implementation Notes

- **Step 4 per-axis order (`design.md:57`):** Apply `Reversed_Limits` (`min <= max` when `has_max`) per axis in X-then-Y order immediately after validating that axis's scalars so paired X/Y fault tests have one clear convention.
- **Lean executable `main` (`design.md:112`):** Keep `def main : IO Unit` in `layout/Layout.lean` free of `native_decide`, `unsafe`, `@[extern]`, `@[implemented_by]`, and `sorry` so `vendor/raven/lean-odin/audit_axioms.py` accepts every declaration in the module.
