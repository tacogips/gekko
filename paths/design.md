# GPU paths for the diagram canvas

Design proposal for `gekko_paths` on Apple Silicon, macOS Metal, Odin dev-2026-12.
Sonnet owns implementation under `paths/`. Neon reviews only. The coordinator
owns task wiring and suite execution. This change defines the contract only.

## What the canvas needs

| Local source under `.raven/path-baseline/` | Behavior to preserve |
| --- | --- |
| `render.rs` (126–253, 290–564) | The caller projects into view points, supplies the canvas mask and resolves z order. Paint shape fill (even-odd), then stroke. Use nonzero for filled heads and diamonds. Preserve connectors, previews and overlays in place. |
| `draw_canvas.rs` (319–423) | Freehand and line strokes, a quad under a closed rectangle outline, a 28-step ellipse returning to its first point, and an arrow with three open subpaths in one stroke. The tool owns its minimum width. |
| `lasso_overlay.rs` (320–359) | Paint highlight quads before a 2-point open polyline with alpha 0.9. The client adds the canvas origin. Selection, hit testing and revision tracking stay outside paths. |

Camera zoom applies once to projected positions, widths and document dash
lengths. The caller resolves presets (dashed 6/4, dotted 1/3, preview 4/3),
color shading and missing styles. The five verbs below are the complete input
language. Clients must lower elliptical arcs to bounded cubic or line sequences
before preparation. Reject unknown verbs. No scene traversal, font rendering,
gradient, arbitrary clip path, window, Rust interface or dependency changes.

## Odin boundary and lifetime

Use values for commands and style, and a single owner for each prepared object.
Suggested names describe responsibilities. No builder or retained input is required.

* `Target` pairs logical `[2]f64` extent with physical `[2]int` extent. Points
  are absolute, top left origin, y down. `Command` has a verb and up to three
  `[2]f64` points in control-first, endpoint-last order. `Style` is a tagged
  choice of fill rule or stroke with width, cap, join, miter limit, borrowed
  dash slice and signed phase. Provide explicit defaults (even-odd or width
  1, butt, miter, limit 4, solid, phase zero).
* `Painter` borrows a ready `metal.Renderer` and owns a reusable pipeline
  built once from embedded MSL on that device. `prepare` takes a painter,
  target, command slice, style, allocator and empty `^Prepared`. It validates,
  builds in temporary storage and publishes only on success. Store device
  identity, exact target, bounds, counts and immutable Metal buffers. A valid
  empty result needs no buffers. Drop all command, dash and scratch references
  before return. Geometry or target changes require new preparation.
* `Draw` borrows a `^Prepared` and supplies a logical `metal.Rect` clip and
  straight normalized `[4]f32` RGBA. Recolor and reclip without rebuilding.
  One draw means one paint. Fill and outline use separate draws. Repeating
  a handle intentionally composites again. Expose enum errors for readiness,
  bad input, unsupported target, limits, allocation and Metal failure.
* Keep owners private in use, initialized in place and never shallow copied.
  Serialize prepare, encode and destruction against mutation. Destroy prepared
  objects before painter, then return the renderer to its owner. On every
  failure unwind acquired references in reverse order and free scratch with
  its allocator. Release temporary library, functions and descriptors after
  pipeline creation. Scope autoreleased objects. Destroy is nil-safe,
  idempotent and zeros the owner. A live owner cannot be initialized twice.
  Require normal retained-reference command buffers. Encoded resources stay
  immutable through completion, even when the host releases its references
  after encoding. Never recycle in-flight bytes or wait in path teardown.

`rrect_commands` writes a closed rounded rectangle into a caller-owned ten-command
array. It emits one cubic for each positive corner radius, in top-left, top-right,
bottom-right, bottom-left radius order. Callers validate and clip radii before
building the command stream.

## Preparation and geometry invariants

1. Validate the whole input, including invisible geometry. Require finite used
   values, valid tags, positive finite extents and scales, nonnegative width,
   miter limit at least one and finite strictly positive dash entries. Check
   derived values before narrowing, dividing, indexing or allocating. A zero
   width yields empty coverage. Empty input and move-only contours are legal.
   Move ends the prior contour and starts another. A segment requires a
   current point. Close adds the missing return edge once and resets the
   current point to the start. Repeated Close is inert. A following segment
   starts a new open contour there. Reject Close before Move. Discard duplicate
   adjacent points and zero-length edges. A wholly collapsed contour paints
   nothing, including with round caps. Never normalize a zero vector.
2. Flatten quadratic and cubic curves by iterative midpoint de Casteljau in
   f64, visiting left before right. Keep endpoints exact. Test controls
   against the **finite** chord in physical pixels, using distance to the
   endpoint for a zero chord. Require at most 1/16 pixel deviation and
   control polygon length minus chord at most 1/16 pixel per leaf. This
   catches collinear reversals. Also subdivide stroked curves until tangent
   variation across nonzero control legs keeps the offset error within
   1/16 pixel (bound by logical radius times maximum axis scale times
   maximum unit-direction difference from the chord). Split at stationary
   reversals first, treating the cusp as a join. Fail if unable to meet
   tolerance within budget. Dash distance is defined on this logical
   polyline, with no claim of exact analytic arc length.
3. Fill closes each open contour implicitly. Preserve directed edges and
   combine **all** contours in a single crossing sum. Never discard a
   contour solely for zero signed area, which can hide a bow tie. Stroke
   closes only on Close. An explicit line back to the start alone keeps
   end caps. Construct stroke regions in logical space before applying
   independent scales `W/Lw` and `H/Lh`, including for rounded target sizes.
4. Empty pattern means solid. Virtually repeat odd patterns twice. Reduce
   phase modulo the positive cycle into [0, cycle), advancing into the
   pattern for positive phase. Restart on Move. Consume alternating on/off
   distances continuously across vertices, curve leaves and the closing
   segment. Split at each boundary, using half-open runs. Join through
   vertices inside an on run and cap at cuts. Merge touching first and
   last on runs across a closed seam, including the seam join. A fully
   on closed loop gets no caps. Charge every transition, including gaps,
   and reject stalled arithmetic. Clip only after dashing.
5. For radius r = width/2 emit a rectangle per on segment. Butt stops
   there, square extends by r along the outward tangent and round adds
   a semicircle. Bridge outer offsets at a turn with a bevel triangle,
   round sector or miter polygon including the center vertex. Use the
   intersection of the two outer offset lines when its distance from the
   vertex divided by r is at most the limit. Otherwise bevel. Straight
   continuations need no join. Exact reversals use a disk for round and
   the existing flat ends for bevel or miter. Use round bridges at smooth
   subdivision points. Bound arc chord sagitta by 1/16 physical pixel
   using the larger axis scale. Share endpoints. Orient every nonempty
   convex stroke piece consistently and use nonzero winding across them
   all. Each interior contributes the same sign even on retracing, so the
   result is the union. Never submit separate translucent pieces.

## Compact representation and Metal coverage

Store each nonhorizontal edge once as a 16-byte directed `float4(x0,y0,x1,y1)`
in pixel coordinates. Canonicalize shared endpoints once. Reject nonfinite
or out-of-range conversions and loss of required nonzero features on narrowing.
Compute conservative bounds from uploaded positions. Group edges by the
8-pixel horizontal bands their half-open y ranges intersect within the target.
Count, prefix-sum and scatter u32 edge indices into contiguous ranges with
one terminal offset. Keep edges beyond the right clip or viewport edge.
They can decide the winding of a visible sample. Never close a clipped
fragment of a contour. Store offsets and indices as packed u32 arrays in
shared immutable buffers. Check Odin/MSL strides, field offsets, alignment
and binding slots with compile-time assertions and a shader fixture.

For each visible draw issue one four-vertex triangle strip over the integer
outer box of geometry intersected with clip and viewport (floor near, ceil
far after clamping). Use full viewport, full scissor, no depth or stencil,
one sample, BGRA8Unorm. Bind buffers and a small copied constant block
(box, pixel extent, fractional clip edges, rule, color) below 4096 bytes per
stage. Convert box edges to NDC as in `metal/renderer.odin`. The strip's
shared diagonal has one raster owner. No texture mask or CPU pixel loop.

The fragment shader takes the pixel floor of stage position and tests a
4 by 4 grid with offsets (2i+1)/8 per axis. Test each sample against the
same half-open scaled clip, including fractional boundaries. Use the band
for that pixel row. For each edge order endpoints by increasing y for
the calculation, retaining original direction as +1 or -1. Count only
when `y0 <= sy < y1` and `(sx-x0)*(y1-y0) < (sy-y0)*(x1-x0)`.
Use identical arithmetic for coincident reversed edges. Horizontal edges
contribute zero. Odd crossing parity or nonzero signed sum selects the
sample. Coverage is the number selected divided by 16. Return straight RGB
and alpha a = input alpha times coverage. Match the quad pipeline's Add
operations, SourceAlpha for source RGB, One for source alpha and
OneMinusSourceAlpha for both destination factors. The stored result over
(D,b) is (RGB·a + D·(1−a), a + b·(1−a)) with UNorm rounding per paint.
This resolves coverage once even at crossings, seams and joins. Separate
paints composite in submission order at pixel resolution.

## Initial hard limits

These are proposed rejection thresholds for the first implementation.
They are testable limits, not measurements of device throughput.

| Resource | Inclusive ceiling |
| --- | --- |
| Target per axis, absolute scaled geometry coordinate including expansion | 16,384 pixels, 65,536 pixels respectively |
| Commands, dash entries before virtual repeat, curve depth | 65,536, 256, 24 |
| Curve nodes visited, dash transitions, generated directed edges before horizontal removal | 262,144 each per preparation |
| Band references total, references per band | 1,048,576 and 8,192 per preparation |
| Live preparation scratch including growth copies, final buffer payload | 32 MiB and 16 MiB per object |
| Draws, sum of 16 × visible box width × rows in band × band count | 4,096 and 2³⁰ sample-edge tests per encode call |

Use checked u64 addition, multiplication and alignment before conversion
to host sizes, u32 or Metal lengths. Enforce device buffer limits too.
Use a bounded depth stack and charge arc pieces before iterating. Bound
band insertion by summing span lengths before scatter. Reject excess
work with a limit error, never truncate, silently coarsen or fall back
to CPU rasterization. Band counts bound signed winding well within i32.
For every band b, offsets start at zero, are monotone and end at the
reference count. Every slot in [offset[b], offset[b+1]) names an edge
below edge count, exactly once for that band. Check these at construction.
The caller budgets the number of simultaneously retained objects.

## Encoding transaction

Follow `text/composite.odin` for preflight and `metal.emit_quads` for the
borrow. Provide read-only `validate_draws`, checked `emit_paths` for an
active encoder and `encode_paths` for one standalone Clear/Store pass.
Use the same private emission loop. Preflight the entire slice before the
first setter or binding, including late, transparent and clipped entries.
Check live owners, device, exact target, buffer lengths, valid color,
finite clip and far edges, and aggregate work. Negative clip origin is
legal, zero extent is empty, negative extent is invalid. Recompute cheap
bounds during emission from stable inputs. No per-call array or Odin heap
allocation, geometry upload, pipeline build, completion wait or readback.

The standalone caller lends an idle uncommitted command buffer and
exclusive descriptor. Check renderer, command and texture devices, finite
clear, full-size level/slice/plane zero 2D render target, usage, format,
sample count, dimensions and overrides. Reject resolve, extra color,
depth, stencil, layered or rate-mapped targets as in the composite.
Snapshot load/store/clear and restore all three if encoder creation fails.
On success set full viewport, end exactly once even when empty, and leave
commit, presentation and optional blit to the caller. Invalid input leaves
the descriptor, command stream and attachment untouched.

The borrowed caller guarantees an active compatible pass and full viewport
with default raster state. Check accessible encoder/device state and bind
full scissor for visible work, since a previous sprite can leave a narrow
one. Leave full scissor and dirty pipeline/bindings. Bind every resource
used. An empty borrow touches nothing. Never open, end or retain the
borrowed encoder. A mixed pass owner validates all spans before opening
the pass, then interleaves quad and path spans in order. Existing text
composite owns its encoder and cannot be spliced into from outside.
No changes to metal, text, bridge, window, mise or other packages.

## Proof and acceptance matrix

Model natural-number counters and lists in `paths/Geometry.lean`, following
`metal/Geometry.lean`. Prove checked append and split preserve capacity,
depth-first stack and fuel bounds, prefix ranges partition the live index
array, scatter writes stay in range and preserve valid edge IDs, and a
target row selects a valid band including the partial last band. Prove
half-open clipping stays in target, coverage count is at most 16, and
filtering invisible draw indices preserves strict order and uniqueness.
Relate each premise to an Odin guard. The proofs cover discrete invariants.
Floating-point geometry, shader layout and blend behavior need direct tests.

| Gate | Fixtures and required observations |
| --- | --- |
| Commands and contours | Empty, duplicate, implicit closure, repeated Close, segment after Close, missing Move, quadratic and cubic with known extrema, coincident endpoints, cusp, collinear reversal. Check endpoints, bounds, finite output and deterministic errors. |
| Fill readback | Same and opposite nested rings under both rules, disjoint islands, bow tie, double trace, horizontal extrema, offscreen enclosing contour. Check holes, parity cancellation and nonzero overlap at single alpha. |
| Stroke readback | All caps and joins, acute limits below/at/above cutoff, reversal, zero width and collapsed contours, open versus closed seam, arrow subpaths, freehand crossing, ellipse and lasso. Check outer tips, gaps and single-alpha intersections. |
| Dash readback | Even, odd, preset and custom arrays, negative and multi-cycle phase, exact vertex cut, curve, multiple contours, closed seam and clipped start. Verify visible intervals, caps and uninterrupted phase. |
| Placement and ordering | Fractional origins and clips on all sides, empty and negative-origin clips, partial last band, 1.25× and unequal rounded scales. Reverse translucent red/blue draws, repeat one draw, fill then outline, quad/path/quad on one encoder with a prior narrow scissor. Check untouched exterior and later bindings. |
| Rejection atomicity | NaN, infinity, overflow, bad tags, tiny dash stall, invalid style, mismatched target/device, stale owner, invalid final draw, incompatible attachment. Seed descriptor sentinels and target, verify unchanged values and zero issued work. Continue using the same encoder or command buffer. Exercise nil-encoder rollback via fault injection. |
| Bounds and lifetime | Test each guard at limit and one over using small injected budgets or counter tests. Force allocator and Metal creation failures, destroy twice, mutate/free inputs after prepare, submit multiple frames before completion, release host owners after encode. Verify no leaks, stale reads or out-of-range indices. |
| Reuse | After warmup count Odin allocations across 1,000 repeated borrowed encodes in bounded submissions. Require zero, stable buffer identities, one draw per visible paint and no geometry reupload. Record edge, reference, byte and work counts for canvas fixtures. |

Run **every readback family at both 1× and 2×** plus the fractional cases.
Use the real production MSL and encoder on a private offscreen texture,
blit to shared storage with 256-byte aligned rows, check completion and
decode BGRA as in `metal/gpu_test.odin`. Only the test harness may wait.
Missing GPU, shader failure or command failure fails the gate.

Build a test-only f64 oracle from original commands, independent of prepared
edges, bins, stroke polygons and production helpers. Use finer independent
curve sampling with convergence checks, signed left-ray crossings with
complementary boundary ties, analytic segment distances and join/cap
predicates, and cumulative-length dash intervals. Evaluate the specified
sample lattice, clip and source-over with per-paint rounding. Compare every
channel of every pixel within two byte values for exact fixtures. Require
unchanged clear bytes outside coverage. For curved fixtures bound differences
by the fraction of samples within a declared boundary tolerance of the ideal
outline (1/8 pixel for selected non-cusp fixtures), plus rounding. Check
dash endpoints separately against measured polyline length error. Include
interior probes and partially covered pixels. Report worst pixel, expected
and actual bytes, scale and fixture. Never exempt an entire edge row.

## Verification handoff

After implementation run from the checkout root in the foreground, with
the local CLI from `mise run build:raven`. Per `vendor/raven/cli/lean.odin`,
prove includes warnings-as-errors compilation and the axiom audit.

| Command | Complete combined output to retain | Design-stage status |
| --- | --- | --- |
| `.raven/raven lean prove paths/Geometry.lean` | `.raven/paths-proof.log` | Unrun, proof source pending |
| `odin test paths -vet -out:.raven/paths-tests` | `.raven/paths-tests.log` | Unrun, Odin and Metal tests pending |

Record each final exit status with its complete log path and confirm that
both GPU scales executed. An incomplete log or skipped readback cannot pass.
Keep generated artifacts under `.raven/`. No GUI or demo is involved.
