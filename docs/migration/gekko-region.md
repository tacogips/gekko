# Drawing a target into part of a frame

Slice `gekko-region`, base `51ed26a`. Implemented and verified with offscreen Metal tests.
[Implementation evidence](#implementation-evidence) records the checks on this checkout.

## Current gap

A host renders several independent views into targets of its own and wants to paint each one into a
rectangle of its window's frame, limited to the parts that nothing covers.

| Fact | Evidence |
| --- | --- |
| `surface.composite` needs source, requested size and attachment to be equal | `surface/surface.odin:531`, `:597`; `composition_valid` in `surface/geometry.odin` |
| It takes a pass descriptor and opens its own encoder, so it cannot run between two painters of an open pass | `surface/surface.odin:531` |
| The image painter draws clipped rectangles into an open encoder, but only from RGBA8Unorm | `images/plan.odin:78` |
| `surface` targets are always BGRA8Unorm | `make_texture` in `surface/surface.odin` |
| `region_blur` with radius 0 copies a region, but the source must have the size of the destination | `size != view.size` in `region_blur.draw` |
| A target does not know that a producer is painting it | `Target` in `surface/surface.odin`; `begin` stores nothing in it |

Already there and reused: the edge rule (`metal/geometry.odin:54`), `set_clip`, `restore_full`, `reset_clip` and
`check_overlay` (`gpu/pass.odin`), `owns_encoder` (`gpu/resources.odin:57`), and the guarded completion
(`attach_guarded`, `surface/surface.odin:382`).

## User journey

1. The host opens an encoder on its window frame and paints what lies below.
2. Each view has produced its target and committed that producer. For each view, from back to front,
   the host calls `composite_region` with the view's rectangle in points and its uncovered parts.
3. The host continues painting in the same encoder, then ends it. The window commits or abandons the frame.
4. After a commit, each view's completion block runs once when the GPU has finished. After an abandoned
   frame no block runs; the host learns of it from the window's `disposition` hook, as with `composite`.

## Public API

New file `surface/region.odin`, package `gekko_surface`:

```odin
MAX_REGION_CLIPS :: 32

Open_Frame :: struct {
	command: ^gpu.Command,
	encoder: ^gpu.Encoder, // open on command, with level zero of target as its only attachment
	target:  ^gpu.Target,
	logical: [2]f64,       // extent of the target in points
}

Region :: struct {
	bounds: gpu.Rect,   // where the whole source goes, in points from the top left
	clips:  []gpu.Rect, // points; 1 ..= MAX_REGION_CLIPS, borrowed for the call
}

composite_region :: proc(c: ^Compositor, t: ^Target, frame: Open_Frame, region: Region, done: ^Completion) -> Error
```

One call draws one source. Several sources in one pass are several calls, each with its own `done`, so
independent owners keep independent books. A single batch call would need one shared completion.

No other public name changes. `surface.composite` and all its callers stay as they are.

## Behaviour

**Pixels.** A pixel is written when its center lies in `bounds`, in at least one clip and in the target. It
takes the source bytes, alpha included. There is no blending, like `composite`. Every other pixel keeps its
value. Clips may overlap each other and reach outside the target. Later calls draw over earlier ones.

**Edges.** An edge `e` in points becomes pixel `ceil(e / logical * pixels - 0.5)`, the rule of
`metal.edge_to_pixel`. A region therefore covers exactly the pixels of a quad with the same rectangle, and clips
that share an edge neither overlap nor leave a gap. The edges of `bounds` are not limited to the target, so a
view that starts left of the window keeps its origin.

**Sharp or filtered.** Let `D` be the snapped extent and `S` the source extent.

- If `|D - S| <= 1` on **both** axes, there is no scaling: texel `i` goes to pixel `first + i` unchanged. When
  `D = S + 1` the last texel repeats once; when `D = S - 1` the last one is not shown.
- Otherwise the source is stretched over the snapped rectangle with a bilinear filter clamped to its edge.
  There are no mip levels: a reduction by more than two skips texels.

The one-pixel tolerance is needed at fractional scales. A 10.5 px wide rectangle snaps to 10 or 11 px depending on
its position, while its source keeps one size. Strict equality would make it alternate between sharp and blurred
while it moves. Any source rounded up or down from the real extent is sharp everywhere (`rounded_source_is_exact`).

**Encoder state.** On success the viewport and scissor cover the whole target again. The pipeline, fragment bytes 0
and fragment texture 0 are changed; the next painter binds its own, as after every Gekko painter.

**Order of work.** All checks, then the pipeline (first use only), then `done` is attached, then drawing, which
cannot fail. So **every** error leaves the encoder and the command untouched, and success always means that `done`
is attached, also when no pixel was covered.

## Refusals

Checked in this order; the first match wins.

| Input | Error |
| --- | --- |
| nil target, command, encoder, frame target or `done`; nil compositor | `Invalid_Argument` |
| compositor not initialized | `Invalid_Use` |
| renderer not ready or replaced | `Unavailable` |
| source without a texture; source begun by a producer that is neither committed nor discarded | `Invalid_Use` |
| source of another or earlier compositor | `Incompatible` |
| no clips, or more than `MAX_REGION_CLIPS` | `Invalid_Argument` |
| destination: above 16384 px, not a single-sample 2D BGRA8Unorm render target, memoryless, of another device | `Incompatible` |
| command: of another queue, already submitted, or without retained references | `Incompatible` |
| encoder of another device; destination is the source, a view of it or shares its root | `Incompatible` |
| `logical`, `bounds` or any clip with a non-finite, zero or negative extent or a non-finite edge | `Invalid_Argument` |
| a `bounds` edge more than 2^23 px from the origin | `Invalid_Argument` |
| the pipeline cannot be built (tried again by the next call) | `Compilation` or `Allocation` |
| the completion cannot be attached | `Encoding` |

2^23 keeps pixel offsets exact in the shader's `f32`. Clips have no such limit because they are cut to the target.

Not detectable: Metal cannot say which command or attachment an encoder belongs to, or whether it was already
ended. That is the host's side of the contract and is stated at `Open_Frame`.

## Ownership and failure

- `composite_region` retains nothing for the caller, as `composite` does not. The caller keeps the target allocated
  and unchanged until `done` ran or the frame was reported abandoned.
- The command retains the texture and the pipeline natively. That is why a command with unretained references is
  refused.
- `done` goes through the existing guard: it runs once for a submitted command and never for a dropped one.
- The region pipeline belongs to the `Compositor`, is built on first use and released by `destroy`. Lazy building
  keeps `init`, its failure tests and the counters of existing callers unchanged.
- After the first call there is no Odin allocation, no new Metal texture, buffer or pipeline. Each call still makes
  the small native guard block, as `composite` does. That is the package's way to report completion.

**A target that is being painted.** `Target` gets a private count `writers`; `Producer` gets `target` and `serial`.

- `begin` sets both producer fields and adds one. `commit`, `discard` and a failed attachment in `end_attach`
  subtract one through `producer_clear`, only while the target still has the texture `begin` saw (equal `serial`).
- `ensure` sets the count to zero with each new texture; `release` clears it with everything else.
- An ended but uncommitted producer still counts: if the frame were committed first, it would show old pixels.
- `composite`, `source` and `borrow` do not look at the count, so their behaviour is unchanged.

## Package boundary

`surface/placement` is a new portable package with the integer decisions and the snapping. It imports only
`core:math`, so tests and Lean rows reach the procedures production calls without a device.

```odin
package gekko_surface_placement
EDGE_LIMIT :: 1 << 23
Range :: struct {lo, hi: int}
snap  :: proc(edge, length: f64, pixels: int) -> (px: int, ok: bool)
exact :: proc(dest, source: int) -> bool
cover :: proc(bounds, clip: Range) -> Range
```

`surface` imports `gpu`, `metal` and `surface/placement`. It must not import window, images, ui, bridge or text.

## Proof scope

`surface/placement/Placement.lean` (core Lean, nothing admitted) states edges as exact fractions `a / b` of a pixel:

| Theorem | Meaning |
| --- | --- |
| `snap_center` | a pixel is right of a snapped edge exactly when its center is |
| `snap_mono`, `snap_whole` | order is kept; whole pixels do not move |
| `rounded_source_is_exact` | a source within one pixel of the real extent is drawn without scaling at every position |
| `cover_iff`, `cover_disjoint` | the box is the intersection; disjoint clips give disjoint boxes |
| `texel_inside`, `texel_identity` | every read is inside the source; texel `i` lands on pixel `first + i` |
| `filter_inside` | the filter coordinate lies strictly between 0 and 1 |

`PlacementDriver.lean` prints 1364 rows (644 `snap`, 144 `exact`, 576 `cover`); a test compares production with each.
Lean does not cover `f64` rounding of general edges, the shader or object lifetime. The pixel tests cover the shader.

No Quint model: the call has no state between frames, and `writers` is a count changed at four places, which the
refusal test drives. `surface/producer.qnt` and its replay stay valid and must still pass.

## Files

| File | Change |
| --- | --- |
| `surface/region.odin`, `surface/region.metal` | new: API, checks, encoding, shader |
| `surface/placement/placement.odin`, `Placement.lean`, `PlacementDriver.lean` | new |
| `surface/surface.odin` | `region` pipeline; `writers`, `target`, `serial`, `producer_clear`; `build_pipeline` takes source and function names; the alias check becomes `aliases` |
| `surface/hooks.odin` | append events `Region_Attach`, `Region_Draw` |
| `surface/check.py` | `IMPORTS` for the two new Odin files; `surface/placement` in all four `CLOSURES` |
| `tests/surface_region/rig_test.odin`, `region_test.odin`, `placement_test.odin`, `check.py` | new |
| `mise.toml` | the new task, `[tasks.test]`, `verify:window-text`, `verify:packages` |
| `README.md`, `ODIN-PACKAGES.md`, `surface/implementation.md` | short sections |

## Tests

Package `tests/surface_region`, built with `SURFACE_TEST_HOOKS=true`, one test thread, `MTL_DEBUG_LAYER=1`. The frame
starts filled with BGRA `{10, 20, 30, 40}`; the source bytes differ at every pixel. The expected image is computed per pixel
from "center inside the rectangle" and a first pixel worked out by hand, never from `placement`.

| Test | Checks |
| --- | --- |
| `placement_rows` | every Lean row; limits and non-finite edges; equality with `gpu.edge_to_pixel` inside the target |
| `position_and_clips` | 2x: point (5, 4) is pixel (10, 8). Whole rectangle, four clips, one partly outside, start at (-6, -4). All other pixels untouched |
| `overlapping_sources` | two sources in one pass, in both orders |
| `fractional_scale_stays_sharp` | 1.5x, 7 points = 10.5 px: from 3.3 it covers pixels 5 to 14, from 3 pixels 4 to 14; sources of 10 and 11 px are both sharp |
| `scaled_source_is_filtered` | 16 x 12 on 8 x 6 and on 32 x 24 against an `f64` bilinear oracle, at most 1 level off |
| `quads_cover_the_same_pixels` | on 61 x 47 px for 40 x 30 points a quad hides the region exactly; a later quad outside the clip is painted |
| `late_completion_reports_once` | the queue is held by a shared event: no callback before, one after |
| `abandoned_frame_stays_silent` | two regions, frame dropped: both guards released, no callback, target usable again |
| `repeated_frames_allocate_nothing` | 5 frames of 3 regions with panicking allocators: one pipeline, no texture |
| `refusals_encode_nothing` | the refusals above except those listed below; then no attach, no draw, no callback, and the committed frame is unchanged |

Not provoked by a test: `Unavailable`, a second GPU, a memoryless or multisampled destination (all decided by code that
`gpu` and `surface` tests already cover), and an extent above 16384, which Metal refuses to create.

### Mutation controls

Each control runs its one test on an unchanged copy, which must pass, then on the changed copy, which must fail with
exit 1, report that one test as run and contain the text.

| Control | Change | Test | Text |
| --- | --- | --- | --- |
| `clip-ignored` | `region.odin`: `clip_range(clip.x, clip.width, frame.logical.x, size.x)` becomes `{0, size.x}` | `position_and_clips` | `clips: pixel (` |
| `origin-clamped` | `region.metal`: `int2(in.position.xy) - c.dest.xy` becomes `int2(in.position.xy) - max(c.dest.xy, int2(0))` | `position_and_clips` | `outside: pixel (` |
| `one-pixel-rounding` | `placement.odin`: `dest - source <= 1 &&` becomes `dest - source <= 0 &&` | `fractional_scale_stays_sharp` | `eleven wide: pixel (` |
| `edge-rounding` | `placement.odin`: `math.ceil(scaled - 0.5)` becomes `math.ceil(scaled)` | `quads_cover_the_same_pixels` | `quads and region disagree` |
| `filter-nearest` | `region.metal`: `filter::linear` becomes `filter::nearest` | `scaled_source_is_filtered` | `worst difference` |
| `scissor-left` | `region.odin`: drop the line `gpu.reset_clip(enc, size)` | `quads_cover_the_same_pixels` | `quads and region disagree` |
| `painting-source` | `region.odin`: drop ` \|\| t.writers != 0` | `refusals_encode_nothing` | `to be Invalid_Use, got None` |
| `retention` | `region.odin`: drop ` \|\| !bool(frame.command->retainedReferences())` | `refusals_encode_nothing` | `to be Incompatible, got None` |
| `disposal-leak` | `surface.odin`: `if submitted_status(status) {` becomes `if submitted_status(status) \|\| status == .NotEnqueued {` | `abandoned_frame_stays_silent` | `an abandoned frame reported completion` |
| `no-completion` | `region.odin`: drop ` \|\| !attach_guarded(frame.command, done)` | `late_completion_reports_once` | `to be 1, got 0` |

## Mise task

Add after `verify:region-blur`:

```toml
[tasks."verify:surface-region"]
description = "Verify clipped composition of a target into an open pass: Lean rows, offscreen pixels, completion, refusals and mutation controls"
depends = ["build:raven"]
env = { MTL_DEBUG_LAYER = "1" }
run = "python -B tests/surface_region/check.py"
```

Append `"verify:surface-region"` to `depends` of `[tasks.test]` and to `wait_for` of `[tasks."verify:window-text"]`.
In `verify:packages` add `--portable surface/placement` to the `darwin_imports.py` line and, before `production_deps region_blur`:

```sh
production_deps surface --require gpu --require metal --require surface/placement --forbid window --forbid images --forbid ui --forbid bridge --forbid text
production_deps surface/placement --forbid gpu --forbid metal --forbid window --forbid ui
```

## Implementation instructions

The prototype directory in the shared notes of this slice holds `edits.patch` (for `surface/surface.odin` and
`surface/hooks.odin`), the new `surface` files and the three test files. They compile and pass. Read them, then use them.

1. Apply `edits.patch`. Check that nothing else in `surface.odin` changed: `surface/check.py` uses exact strings from it.
2. Add `surface/placement/` and `surface/region.*`. Keep the names, the check order and "attach before draw".
   Keep `surface/composite.metal` unchanged.
3. Extend the contract comment at the top of `surface.odin` by one bullet: `composite_region` draws into an encoder the
   host opened, and refuses a target whose producer is not committed or discarded.
4. `surface/check.py`: add to `IMPORTS`
   `"surface/region.odin": {"../gpu", "placement", "core:sys/darwin/Foundation"}` and
   `"surface/placement/placement.odin": {"core:math"}`; add `"surface/placement"` to each set in `CLOSURES`. Its 13
   controls and row counts do not change.
5. Add the three test files. Every test must wait until its commands have finished or been disposed before a mailbox on
   its stack goes away, also on early returns after a commit.
6. Write `tests/surface_region/check.py` after `tests/rest_gekko/check.py`, with `scripts/check_modes.py`,
   `gate_verdicts.py` and `shared_build.py`:
   - run `.raven/raven lean prove` on `Placement.lean` and require the axiom audit line with at least one theorem; run
     `lean olean`; run the driver with `-DwarningAsError=true` and `RAVEN_LEAN_OLEAN` and `LEAN_PATH` set to a directory in
     the evidence; require 644, 144 and 576 rows without duplicates;
   - pass the rows file to the test binary as `SURFACE_REGION_ROWS`;
   - per mode from `check_modes.modes()`, build once with `-vet`, `SURFACE_TEST_HOOKS=true`,
     `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and `ODIN_TEST_THREADS=1`, run everything, and require exactly the number of
     `@(test)` tags, success, and no Metal validation message other than the banner;
   - run the controls in mode `none` only, on private copies of `surface`, `gpu`, `metal`, `gputest` and `tests/surface_region`
     with `vendor` linked. Each anchor must occur exactly once. Select the test at run time;
   - keep logs and `manifest.json` in `.raven/surface-region-check.*`, clean up only the private run directory.
7. Edit `mise.toml` as given above. Remove no task.
8. `README.md`, *Offscreen surfaces*: a short example of `composite_region` in an open pass, the one-pixel rule, the filter
   and the lifetime rule. `ODIN-PACKAGES.md`: one paragraph on `surface/placement`. `surface/implementation.md`: the new
   files in its table.
9. Name no consumer product and no kind of content in code or comments. Put no machine path or user name in a file.
10. After each edit run the prebuild type check. At the end run `verify:surface-region`, `test:surface`, `verify:region-blur`,
    `verify:packages`, `verify:safety` and `verify:check-modes`, and `python -B tests/driver_controls/test_drivers.py`.
    Report every exit status and log. Update the status line of this document with what really ran.

## Gekko gaps

- None is left for flat, clipped composition. How a consumer switches: it opens the encoder on the window frame itself, for
  example with `gpu.begin_preserving`, and passes its uncovered parts as `clips`. It replaces the `composite` call of the embedded
  view, and keeps its presentation records and the `disposition` hook as they are.
- The consumer's view rejects placements that are not the whole window today, and that check is the consumer's to remove.
- Several focused text panes in one window need a pane API. That is a separate request, not part of this slice.
- Duplicated between Emaki and Bukko: the bookkeeping of presentation records per frame, and the mapping of inherited clips
  and pointer positions into a view. Both are product policy today.
- Inside Gekko, `region_blur` has its own copy of the alias check. It stays, because another change is working on nearby files.

## Left open

- Blending, opacity and rounded corners of a region. Clips are rectangles.
- Mip levels or a better filter for strong reduction. A producer should render at about the size it is shown.
- Subpixel motion of a filtered region: its edges move in whole pixels.
- Presentation in a visible window. All checks are offscreen.

## Design evidence

| Question | Result |
| --- | --- |
| Does the Lean contract hold? | `raven lean prove` on `Placement.lean`: axiom audit ok, 32 theorems including generated ones |
| Do the prototype tests pass? | All 10, `-vet -o:none`, with Metal validation and memory checks |
| Can a completion handler be attached while the encoder is open? | Yes, without a validation message |
| Are the controls effective? | Each of the 10 failed its test with the text above. `edge-rounding` survived the first choice of rectangle, which was then changed. After the last test edits, `edge-rounding`, `filter-nearest`, `scissor-left`, `retention` and the unchanged tree were run again |
| Do existing `surface` tests pass with the change? | 20 of 26. The other 6 compare Lean rows and stopped because the prototype run did not supply the rows file; they must be run by `test:surface` |
| Do the replay, the consumer and `region_blur` still compile? | Yes, `odin check -vet` |

Not run at design time: `tests/surface_region/check.py` (not written), the replay, `test:surface`, `verify:region-blur`,
`verify:packages`, `verify:safety` and the `-o:speed` build.

## Implementation evidence

| Check | Result |
| --- | --- |
| `mise run --jobs 2 verify:surface-region` | Passed at `-o:none`. All 10 tests, 1,364 Lean rows and 10 mutation controls ran. Each control passed on the unchanged binary and failed with its expected assertion on the mutant. |
| `Placement.lean` | Raven audited 37 declarations and 32 theorems. The proof covers exact rational edges and integer placement. Offscreen tests cover rounding and shader behavior. |
| `mise run --jobs 2 test:surface` | Passed 26 tests, 13 mutation controls and the existing Quint replay with 11 directed and 100 generated traces. |
| Address and thread sanitizers | Each ran all 10 region tests at `-o:none` with Metal validation and fatal memory tracking errors. |
| Package checks | The existing surface suite passed its source and dependency closure checks. The independent gate owns `verify:packages`. |

The release build and presentation in a visible window remain unverified in this slice.
