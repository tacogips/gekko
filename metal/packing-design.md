# CPU packing for ordered Metal quads

Design for macOS Apple M4 and Odin dev-2026-12. The reference is
`ca6d94b32d09d98da66b5eeb4b89c0aa26f8a068`. It already instances 127 quads
per full draw and leaves its stack array uninitialized. The older
`batch-tests.md` comparison against individual draws cannot establish a win
here. The hypothesis is that validating dimensions once, reusing checked
far edges and processing independent edges together reduces CPU time at
identical draw and byte counts.

## One packing path

Keep all public signatures, types, defaults and error behavior. Leave
`geometry.odin`'s public scalar operations intact as a reference. Put the
candidate in the loop shared by all calls to `emit_quads`. Use a private,
testable packing helper with read-only access to one input, call-local
dimensions and a destination slot. Return visibility. No source pointer
escapes. Avoid copying the entire Quad or constructing an intermediate
record list. Check optimized output before attributing savings to copy
elimination or vectorization.

| Entry | Required behavior |
| --- | --- |
| `encode_quads` | Keep forwarding with nil stats, default opaque black or the supplied clear. This covers the Metal, bridge and window demos and the timed benchmark. |
| `encode_quads_stats` | Zero supplied counters before any validation. Preserve readiness, command, descriptor, attachment, device, BGRA8Unorm, sample count one and extent checks, error precedence and static strings. Snapshot texture dimensions once. Clear and store even with no hits. Set full viewport and end the created encoder once. |
| `emit_quads` | Empty input or nil renderer, encoder or pipeline returns before binding. Otherwise bind the quad pipeline once, even on all misses. Preserve this bind **before** returning on invalid dimensions. Leave stats untouched on no draws. |

The fused pass in `text/composite.odin` emits quads before sprites.
`text/interleave_test.odin`, `text/bench_interleave` and `paths/gpu_test.odin`
also exercise repeated borrows around other draws. Never infer pipeline
state from a previous call. Leave viewport and current scissor untouched,
including a caller's narrow scissor. Geometry and counts use the full
supplied target. Leave quad bindings dirty. Each borrow flushes its own
tail before returning. Never open, end, release or retain the borrowed
encoder, change load/store actions, submit, present or wait. No changes to
other renderers, shader, dependencies or pass ownership.

## Candidate sequence

1. Hoist the scalar target predicate to the borrow boundary after the bind.
   Both logical lengths must be finite and strictly positive and both
   integer pixel lengths positive. Invalid means every input would miss.
   Keep standalone validation for its errors. Cache f64 and f32 conversions
   of pixel dimensions independently from the integers. No cached ratios.
2. Start scalar. Reject either sign of zero alpha and nonpositive rectangle
   extents early. Use ordered comparisons so unordered values cannot pass.
   A short circuit must itself imply rejection. For every survivor check
   all four straight f32 channels in [0,1], all eight f64 rectangle fields
   finite, and both widths and heights positive. Form each far edge once
   as origin plus extent in f64. Require all four sums finite **before**
   clamping. A finite origin and extent can overflow. Never rescue that
   input by clipping. Reuse those exact rounded sums.
3. Compute lower edges with max(bounds origin, clip origin, 0) and upper
   edges with min(bounds far, clip far, logical length), retaining scalar
   operand order and tie behavior. Reject if either lower >= upper before
   division. This handles disjoint and touching rectangles and a positive
   width lost to rounding. No epsilon or area threshold.
4. For each edge e on axis (L,N), compute in f64
   `v = ceil(((e / L) * f64(N)) - 0.5)`. Select 0 if `!(v > 0)`, N if
   `v > f64(N)`, otherwise `int(v)`. Preserve the conversion width and
   guards, including for direct callers. Reject if left >= right or
   top >= bottom in pixels. Coverage is half-open. An exact scaled
   center k + 0.5 maps to k at either end. Rounded machine operations
   decide near ties, even when ideal center membership differs.
5. Write the live slot only for a hit. At offset 0 store left, top, right,
   bottom using X = `(2 * f32(p)) / f32(w) - 1` and
   Y = `1 - (2 * f32(p)) / f32(h)`. At offset 16 copy straight RGBA
   bit for bit, including negative zero RGB. Initialize every byte before
   advancing count. Keep 16-byte alignment and 32-byte stride.
6. Measure a second variant pairing X/Y in two f64 lanes per corner for
   sums and edge mapping. Each pair uses [lw,lh] and [w,h] in matching
   lanes. Use exact vector ceil only if lowering matches scalar semantics.
   Keep scalar guards and conversions where needed. For NDC pair left
   with right and top with bottom so subtraction direction stays fixed,
   then interleave. Prefer within-quad lanes to avoid gathering records,
   speculative invalid conversions and partial groups at flushes. Use
   alignment-safe loads. Inspect speed-build arm64 instructions for real
   divides, rounding, spills, extra copies and contraction. Retain scalar
   stages wherever equivalence or benefit is unclear.

Across variants keep baseline operation order, precision and rounding
within each lane. No reciprocal multiplication, reassociation, new fused
operations, fast math, flushing small values, narrowing pixel indices or
assuming finite inputs. No scene, size, scale or clip shortcuts.

## Submission and proof obligations

At every input boundary the concatenation of submitted records and the
live stack prefix equals the scalar visible sequence so far, duplicates
included. All submitted batches are full and count is in 0..126. A miss
changes nothing. A hit writes slot count, increments and immediately
flushes at 127, resetting count. Finish once if count > 0. Reuse the
existing flush helper and one uninitialized stack array. Metal copies
exactly 32n bytes at vertex slot zero before reuse, with 1 ≤ n ≤ 127 and
32n ≤ 4064 < 4096. No stale tail, new per-frame allocation, mutable global
or persistent in-flight storage.

Each upload precedes one four-vertex triangle strip starting at zero with
n instances starting at zero. Keep TL/TR/BL/BR and additive blending with
RGB factors SourceAlpha and OneMinusSourceAlpha and alpha factors One and
OneMinusSourceAlpha. No sorting or occlusion removal. Add actual u64
draws, visible and bytes at flush if stats are supplied. For V hits the
increments are ((V + 126) div 127, V, 32V). Sum per call across borrows.
Two one-hit calls issue two draws.

Extend `Batch.lean` for the selected algorithm. Model the reference as
mapping each input to an optional record with a repeated pass predicate,
a reject predicate and remaining conversion. Model the candidate as an
outer pass branch and early rejects. Prove by cases on pass validity and
induction on inputs that both yield identical `run` states from any
initial state, including all-none input versus immediate return. Require
early rejection to imply scalar absence and prove the specific predicate
decomposition by Boolean cases. For paired edges prove projecting
componentwise stages and interleaving gives the scalar L,T,R,B tuple
for arbitrary axis functions. Compose with `batching_correct` for identical
finished batches, order, bounds and counts. Treat the pipeline bind as
a separate observable effect checked on device.

`Geometry.lean` establishes natural interval facts. Neither those facts
nor abstract lane functions prove IEEE behavior, Odin code generation,
Metal copies or blending. Audit both files with the local `.raven/raven
lean prove` command, without placeholders or added axioms.

## Correctness gates

Retain every existing test. Run `odin test metal -vet -debug` and
`odin test metal -vet -o:speed` with distinct `-out:` paths under
`.raven/`. Require both modes to pass the following checks.

- Compare production packing against independent unchanged scalar
  `quad_pixel_box`, `ndc_x`, `ndc_y` and original color. Compare visibility,
  integer edges before narrowing, and every live record byte. Use fixed
  seeds, random bit patterns and constructed hits. Record seed, input bits,
  target and first differing lane. Include every field independently with
  NaNs, ±infinity, ±0, subnormals, extreme finite values, sum overflow
  hidden by a small clip, cancellation, colors just outside [0,1] and
  smallest positive alpha. Include invalid dimensions on each axis.
- Exercise exact half centers and adjacent representable values on both
  ends of both axes, shared edges, negative origins, one-center and
  no-center slivers, 1×1, odd nonuniform scales and changing targets.
  Include CPU-only pixel sizes around f32 precision loss. Test empty,
  all rejected, 1, 126/127/128, 253/254/255, 381/382 and 398 hits,
  injecting misses around flushes and overlapping translucent duplicates
  across boundaries. Check stale tails and unchanged input.
- Render identical scenes through a frozen test-only scalar reference
  loop and the real candidate on the same device. Compare every active
  BGRA8Unorm byte after completed blits, excluding row padding. Cover
  both wrappers, transparent and opaque clears, repeated borrowed calls
  with seeded additive and nil stats, a restricted scissor, intervening
  state changes and subsequent draws. Verify empty versus nonempty
  rejected bind behavior with a distinguishable prior pipeline and a
  controlled follow-up draw. Check invalid extents, nil guards and
  standalone failure resets. Keep existing CPU blend tolerances only
  for their original tests. Require zero device-to-device differences.
  Missing GPU or failed completion blocks acceptance.

## Performance decision

Run `mise run bench:quad-pair` for each viable variant. Use the coordinator's
unchanged paired harness, mode 0 from the full reference hash above and
mode 1 from the candidate, both optimized with Metal validation off.
Require three complete runs of 28 unique rows each, valid positive finite
timings, exact baseline BGRA equality and matching visibility, bytes and
draws. The 14 scenes are solid 0, 1, 32, 126, 127, 128, 1024, 4096, 16384,
clipped 128, 1024, 4096, 16384 and culled 16384.

Each mode has ten warmups and 61 samples with alternating submission
order on one queue and 1600×1200 target. CPU timing covers standalone
encoding. GPU timing uses command timestamps. Completion waits, extra
stats frame and readback are outside the CPU interval. These numbers
cannot establish end-to-end or borrowed-only latency.

Report all scene pairs in microseconds, CPU and GPU medians and p95,
with median and min–max across runs. For each run compute paired CPU
saving as 100 × (baseline median − candidate median) / baseline median.
Report all three savings and their median and median absolute deviation
as a noise estimate. Apply the same summary to GPU times. Flag tail
or GPU regressions for investigation.

Proposed conservative rule for each solid 1024, 4096 and 16384 case
requires positive savings in all three runs and median saving greater
than twice its median absolute deviation. Reject a consistent slowdown
on any clipped or culled case. Treat repeated losses beyond noise or
a broad negative trend across controls as unresolved even with mixed
signs. Show small cases and absolute deltas too. Three runs give a
descriptive spread, no statistical guarantee. Require independent
coordinator confirmation and the full suite. If results are inconclusive
or no variant qualifies, retain the reference path and added tests and
report the negative or inconclusive result without claiming a speedup.

Keep complete foreground logs, final exit statuses, tool versions and
all three CSV paths under `.raven/` with evidence indexed in
`metal/packing-*.md`. A partial run or incomplete log cannot pass.

## Design verification

The existing models passed compilation and axiom audit with the pinned
CLI. These results cover the reference models only. Candidate proofs,
debug and optimized tests, device comparisons and timings remain pending.

| Foreground command | Final exit | Complete log from checkout root |
| --- | ---: | --- |
| `.raven/raven lean prove metal/Geometry.lean` | 0 | `.raven/packing-design-27-Geometry.log` |
| `.raven/raven lean prove metal/Batch.lean` | 0 | `.raven/packing-design-27-Batch.log` |
