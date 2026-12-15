# Implementation: inline emphasis on one shaped line

Implements the approved `design.md` (see `design-review.md`, verdict approved) in package `gekko_text` under `text/`.

## Verification status (read this first)

Earlier evidence run `.raven/text-emphasis-check.6r2kjqb1` passed (29 commands, 109/109 tests) before the review round. In this repair round **the shell denied `mise exec -- python -B text/emphasis/check.py`** (approval required), so the edits below are **unverified** (not compiled or run). The command node must rerun, in order:

Repairs this round (source edits only):

* `emphasis_ink_test.odin`: bold opaque width asserts strict `w_em > w_up`.
* `emphasis_test.odin`: combining-mark ownership asserts exact `et_same`; direct-mode allocation count is exactly 1 (2 only if scratch was acquired); validation adds `-Inf` channel and scales, combined-error precedence and destroyed-line cases.
* `check.py`: mutant suites run with `ODIN_TEST_THREADS=1` (removes the stale-style global data race); each mutant must fail inside its named test with no memory/validation diagnostics.
* `CGContextConcatCTM` is called via the pinned `CG.ContextConcatCTM` binding (deviation 2 below is obsolete).

Still open from `review.md`, not implemented: Metal clip/early-destroy/translucent readbacks, expanded shaping snapshot, ligature and RTL linear-oracle and `emph_union` tests, full-bitmap alpha comparisons, extra Lean theorems and vectors, Quint block-partition and destroy-fold invariants plus transition coverage, controls driven by real Odin output.

```sh
mise run build:raven
mise exec -- python -B text/emphasis/check.py
```

Expect to iterate: the first real compile of `emphasis.odin`, the two Odin test files, the Lean files and the Quint model has not happened. Syntax or API mismatches (see "Highest-risk guesses") are plausible. The gate script fails closed, prints each command's exit code and full log path, and ends with `EMPHASIS CHECK PASS` or `EMPHASIS CHECK FAIL: <reason>`.

Unchecked commands: `odin test text` (debug and speed), `odin test tests/imports`, consumer and bench builds, `deps.py` closure, `.raven/raven lean prove|olean`, `lean --run Vectors.lean`, `.raven/raven quint check`, `quint test|run --backend rust`, `otool -L`, the negative compile, the mutants and every measurement. No timing, work count, coverage or pixel number exists yet.

## Files

| File | Role |
| --- | --- |
| `text/emphasis.odin` | Production: public `Emphasis`, `Emphasis_Flags`, `Emphasis_Run`, `rasterize_emphasized`; private pure decisions (`emph_validate`, `emph_plan`, `emph_style_at_stop`, `emph_style_at_unit`, `emph_union`, `emph_box`, grouping helper `Emph_Group`), the draw path (`emph_core`, `emph_measure`, `emph_preflight`, `emph_draw_runs`, `emph_paint_span`) and the test-only `Emph_Probe`. |
| `text/emphasis_test.odin` | Package tests: built-in and Lean vector adapter, grouping and lifecycle replay adapter, validation matrix and precedence, byte-for-byte compatibility with `rasterize_styled`, collapsed mark, shaping stability, allocation-failure sweep, bounded work and `WORK` rows. |
| `text/emphasis_ink_test.odin` | Ink angle, weight, unchanged neighbors, overhang against an independently drawn oversized canvas, alpha rules, intrinsic emoji colors, and offscreen Metal readbacks at 1x and 2x. |
| `text/emphasis/Emphasis.lean` | Pure model and theorems (below). |
| `text/emphasis/Vectors.lean` | Independent vector emitter (box 400+, grouping 1300+, projection/plan 100+, flags 11 rows). |
| `text/emphasis/Emphasis.qnt` | Quint model of grouping transitions and of the one-call resource protocol with a prefix fold. |
| `text/emphasis/check.py` | Executable gate. |
| `text/emphasis/consumer/main.odin` | External consumer on the public API only (positional `Color_Run`, all four flag combinations, mixed records, rejection). |
| `text/emphasis/bench/main.odin` | Warmed timing for normal, dense, Japanese and mixed lines across ordinary, styled, flags-clear and emphasized. |

No existing production file changed. `styled.odin`, `raster.odin`, `line.odin`, `index.odin`, the painter, Metal, `scene_paint` and `Color_Run` are untouched, so the color-only path, positional `Color_Run` callers and `rasterize`/`rasterize_styled` are source and behavior compatible by construction.

## Behavior as implemented

* Validation order follows design step 1-2: nil or empty runs delegate to `rasterize`; otherwise nil output (zeroed first), nil line, unready line, then default color, record count (at most scalars), every record's color and raw flag bits (mask 3 on the underlying byte), in-order signed bounds and scalar-start endpoints, then both scales. Any violation is `.Bad_Input`, even for an invisible record. Nothing is allocated before this passes.
* `emph_plan` projects endpoints with `stop_ceil_byte`, drops empty intervals, and returns visibility, a flag union over **visible** segments only, color multiplicity (invisible segments included, as `styled_plan`) and common alpha. No visible segment: `rasterize` with transparent. No visible flags and one color: `rasterize`. Otherwise the emphasized path, which for zero flags has zero padding and so equals `rasterize_styled` pixels, bounds and error order.
* Bounds (`emph_box`): scale first (`.Bad_Input`), malformed advance, ascent, descent, shear, bold or ink edge (`.Native`), then `L = l + min(0, H*b)`, `R = r + max(0, H*t) + D`, outward rounding with one pixel of padding, every padded edge checked `< 1e7` before narrowing, dimension 1..16384, then the 2^28 byte cap by division. Padding is horizontal only; vertical extent is unchanged.
* Draw: one lazily allocated index copy at most (or direct pointers), one bitmap, one context. Each visible span issues one strike (two with bold), each inside its own graphics state with a shear-and-offset `CGContextConcatCTM`, identity text matrix, pen at zero and an explicit `CT.RunDraw` range with a positive count. Common alpha is applied once afterwards with the existing rounded multiplier; varying alpha uses context alpha, with `a / (1 + sqrt(1 - a))` per strike for bold.
* Resources: space created, measurement context acquired and released before the pixel allocation, draw context flushed and released, then the space released **before** the alpha sweep and publication (review note 2). Scratch is freed in `emph_draw_runs` before the context is released. On failure the destination stays zero and the private pixels are freed. Success moves the local bitmap into the output once.
* Test-only `Emph_Probe` (nil in production) counts glyphs, lookup steps, spans, strikes, draws, scratch bytes and bitmaps, forces the index copy, injects a failure at a named site and records the ordered events used by the Quint replay.

## Proofs and models

`Emphasis.lean` (imports `text.Styled`): `project_style`, `lookup_style_end`, `owner_style` instantiate the generic projection laws for complete style values (color and flags); `visFlags_transparent` (transparent segments contribute no flags); `expand_goBlocks`/`expand_blocks` (the grouping accumulator expands back to the input in order); `limit_ok`, `limit_reject_a..d`, `floor_le`, `box_scale_first` (checked bounds, strict edge guard, scale precedence). Only `omega`, `simp`, `rfl`, `decide` and induction are used; `check.py` also scans for `sorry`, `axiom`, `unsafe` and `native_decide`.

Proof limits (precise): the models assume valid line tables and native measurement containment. They do not verify the binary-search code, IEEE rounding, Core Text behavior, the allocator or Metal. The arithmetic vectors use exact dyadic operands (numerators over 1024) compared against production f64; nonbinary design constants are covered only through those dyadic stand-ins (shear 205/1024, bold 683/1024), and the real 0.2 and `size/24` are covered by the pixel tests instead.

Quint: `begin_run`, `push`, `finish`, `abort` against the real grouping helper; `rasterize(copy, fault)` and `destroy` against the real private implementation, comparing result, owner and the full ordered event list; `safe` folds every prefix with the resource-lifetime rules. Replay: `check.py` flattens ITF traces to `STEP` scripts, `emphasis_replay` runs them through the production helper and `emph_impl` and prints `OBS` rows, and `check.py` compares every field of every step including step 0. Bounded exploration (100 seeded traces of 32 steps plus 12 directed scripts) covers exercised histories only.

## Deviations from the design (deliberate, for review)

1. **No refactor of `styled.odin` or `raster.odin`.** The design suggested sharing validation, plan, lookup and the measured union through compile-time specialization. Because nothing could be compiled here, I duplicated those small decisions in `emphasis.odin` and left the existing files untouched, which makes color-only compatibility trivially safe. Cost: duplicated logic that could drift. Equivalence is tested byte for byte against `rasterize_styled` and `rasterize`.
2. **`CGContextConcatCTM` is bound locally** (`foreign import` of CoreGraphics, `link_name = "CGContextConcatCTM"`) because the pinned `core:sys/darwin/CoreGraphics` could not be inspected and no existing source uses it. If the package already exports `ContextConcatCTM`, the local binding can be replaced with it.
3. **Trace transport.** The design has the Odin side read ITF traces. This implementation has `check.py` flatten ITF into `STEP` scripts listed in `EMPHASIS_TRACE_MANIFEST` (one `<script> <observed-output>` pair per line), to avoid a JSON parser in the test. Step counts and every field are reconciled against the ITF in Python. Vector input rows are `IN <kind> <id> k=v ...`, output rows `OUT ...`; expected columns never reach Odin.
4. **Direct index pointers.** The replay fixture's `direct` mode assumes Core Text exposes `RunGetStringIndicesPtr` for the fixture text; the adapter fails (not skips) if it does not. Copy-mode traces do not depend on this.
5. **Lean arithmetic scope.** `Vectors.lean` models box arithmetic with exact integers over dyadic operands. `Styled.lookup` takes the first matching run while Odin takes the last record starting at or before the stop; they agree for valid disjoint input, which the vectors only generate.
6. **Metal clips through ink and fractional-clip variants are not implemented**; the GPU test covers 1x and 2x, a fractional pen, transparent and opaque clears, line destroyed before upload, readback compared with an independent CPU source-over model within 2 bytes and angle, weight, neighbor checks on the readback. Add clipped draws if the clip rectangle convention (`metal.Rect`) is confirmed.
7. **Production dependency export and `otool -L` baseline comparison** are reduced to: `deps.py` source list must be exactly `metal` and `text` before and after, the consumer must link only `/System` and `/usr/lib` libraries, and a negative compile must fail on `text.emph_box`. No stored baseline exists to diff against.

## Highest-risk guesses (most likely first compile or run failures)

* `ODIN_TEST_NAMES=gekko_text.<test>` name format used by the mutant gate (package name is `gekko_text`).
* `math.nan_f64`, `math.inf_f64`, `math.nan_f32`, `math.inf_f32` spellings and `os.get_env_alloc`/`read_entire_file`/`write_entire_file` signatures copied from existing tests (the last three are used identically in `images/vectors_test.odin`).
* Quint syntax details (`List(...)`, `.concat`, `.append`, tuple projection `._1`, `run ... = init.then(...)`), and Lean tactic details in `expand_goBlocks`, `limit_ok` and `Vectors.lean` list comprehensions. The first `.raven/raven lean prove` and `quint check` will show them.
* Direct-mode replay depends on the native index pointer (item 4).
* Tolerances in pixel tests (slant within 2 px with predicted > 4 px, weight within 25%, upright neighbors exact) are untested against real glyph rasterization.
* The `-define:ODIN_TEST_NAMES` filtered test count (`Finished 3 tests`) and the log scrubbing patterns in `check_test_log` are modeled on `scene_paint/check.py`.

## Handoff notes for the coordinator

* Mutation discipline in `check.py`: copy `text/` and `metal/` to the evidence directory, run the three named tests unmodified first (must report three passing tests), then apply one isolated edit per mutant (`EMPH_SHEAR :: 0.0`, drop the extra strike, leak the previous record's flags into the default style), requiring exit failure and the exact diagnostic (`slant centroid`, `weight coverage`, `neighbor pixels`). Tests use independent design constants (`DESIGN_SHEAR`, `design_bold`) so the mutated constant cannot redefine the expectation. Comparison and proof controls name the exact vector id and field, trace step and field, and theorem (`limit_ok`).
* Quint commands follow review note 1: `quint test --backend rust --out-itf` for named `run ...Test` scripts and `quint run --backend rust --invariant safe --out-itf` for seeded traces.
* Run `mise run test` on integration as stated; `text/emphasis/check.py` is not wired into `mise.toml` (no edit was requested).
