# Implementation: inline emphasis on one shaped line

Implements the approved `design.md` (see `design-review.md`, verdict approved) in package `gekko_text` under `text/`.

## Verification

See [tests.md](tests.md) for executed checks and remaining review items.
The audited model now proves default gaps, collapsed projection, maximal
contiguous blocks, strike containment and rejection at allocation boundaries.
The Quint oracle stores input styles separately from the streaming cursor.
It closes blocks at adjacent key changes and checks committed spans after
every action. Destroy folds its events from the preceding pixel ownership.

## Files

| File | Role |
| --- | --- |
| `text/emphasis.odin` | Production: public `Emphasis`, `Emphasis_Flags`, `Emphasis_Run`, `rasterize_emphasized`; private pure decisions (`emph_validate`, `emph_plan`, `emph_style_at_stop`, `emph_style_at_unit`, `emph_union`, `emph_box`, grouping helper `Emph_Group`), the draw path (`emph_core`, `emph_measure`, `emph_preflight`, `emph_draw_runs`, `emph_paint_span`) and the test-only `Emph_Probe`. |
| `text/emphasis_test.odin` | Package tests: built-in and Lean vector adapter, grouping and lifecycle replay adapter, validation matrix and precedence, byte-for-byte compatibility with `rasterize_styled`, collapsed mark, shaping stability, allocation-failure sweep, bounded work and `WORK` rows. |
| `text/emphasis_ink_test.odin` | Ink angle, weight, unchanged neighbors, overhang against an independently drawn oversized canvas, alpha rules, intrinsic emoji colors, and offscreen Metal readbacks at 1x and 2x. |
| `text/emphasis_oracle_test.odin` | Independent cursor, style and union checks. |
| `text/emphasis/Emphasis.lean` | Pure model and theorems (below). |
| `text/emphasis/Vectors.lean` | Independent vector emitter (3,317 rows covering box, grouping, projection and dispatch, flags, ranges, UTF-16 and union). |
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

`Emphasis.lean` (imports `text.Styled`): `project_style`, `lookup_style_end`, `owner_style` instantiate the generic projection laws for complete style values (color and flags); `visFlags_transparent` (transparent segments contribute no flags); `expand_goBlocks`/`expand_blocks` (the grouping accumulator expands back to the input in order); `limit_ok`, `limit_reject_a..d`, `floor_le`, `box_scale_first` (checked bounds, strict edge guard, scale precedence). `plan_agrees` equates segment visibility and flags with a scan over nonterminal stops. Only `omega`, `simp`, `rfl`, `decide` and induction are used; `check.py` also scans for `sorry`, `axiom`, `unsafe` and `native_decide`.

Proof limits (precise): the models assume valid line tables and native measurement containment. They do not verify the binary-search code, IEEE rounding, Core Text behavior, the allocator or Metal. The arithmetic vectors use exact dyadic operands (numerators over 1024) compared against production f64; nonbinary design constants are covered only through those dyadic stand-ins (shear 205/1024, bold 683/1024), and the real 0.2 and `size/24` are covered by the pixel tests instead.

Quint: `begin_run`, `push`, `finish`, `abort` against the real grouping helper; `rasterize(copy, fault)` and `destroy` against the real private implementation, comparing result, owner and the full ordered event list; `safe` folds every prefix with the resource-lifetime rules. Replay: `check.py` flattens ITF traces to `STEP` scripts, `emphasis_replay` runs them through the production helper and `emph_impl` and prints `OBS` rows, and `check.py` compares every field of every step including step 0. Bounded exploration (100 seeded traces of 32 steps plus 12 directed scripts) covers exercised histories only.

## Deviations from the design (deliberate, for review)

1. **No refactor of `styled.odin` or `raster.odin`.** The design suggested sharing validation, plan, lookup and the measured union through compile-time specialization. The implementation duplicates those small decisions in `emphasis.odin` and leaves the existing files untouched, which makes color-only compatibility trivially safe. Cost: duplicated logic that could drift. Equivalence is tested byte for byte against `rasterize_styled` and `rasterize`.
2. The implementation uses the pinned Core Graphics binding for context transforms.
3. **Trace transport.** The design has the Odin side read ITF traces. This implementation has `check.py` flatten ITF into `STEP` scripts listed in `EMPHASIS_TRACE_MANIFEST` (one `<script> <observed-output>` pair per line), to avoid a JSON parser in the test. Step counts and every field are reconciled against the ITF in Python. Vector input rows are `IN <kind> <id> k=v ...`, output rows `OUT ...`; expected columns never reach Odin.
4. **Direct index pointers.** The replay fixture's `direct` mode assumes Core Text exposes `RunGetStringIndicesPtr` for the fixture text; the adapter fails (not skips) if it does not. Copy-mode traces do not depend on this.
5. **Lean arithmetic scope.** `Vectors.lean` models box arithmetic with exact integers over dyadic operands. `Styled.lookup` takes the first matching run while Odin takes the last record starting at or before the stop; they agree for valid disjoint input, which the vectors only generate.
6. **Metal readback.** Tests cover fractional positioning and clipping, 1x and 2x, transparent and opaque clears, and translucent negative bearings. The clipped draws release the source bitmap before readback. See the test report for remaining coverage.
7. **Production dependency export and `otool -L` baseline comparison** are reduced to: `deps.py` source list must be exactly `metal` and `text` before and after, the consumer must link only `/System` and `/usr/lib` libraries, and a negative compile must fail on `text.emph_box`. No stored baseline exists to diff against.
