# Syntax colors on one shaped line

This design covers macOS AppKit and Metal, Odin dev-2026-12, package
`gekko_text`. This handoff changes only this document. Future implementation
belongs in `text/styled.odin`, `text/styled_test.odin` and `text/Styled.lean`.
Extract private common raster helpers in `text/raster.odin` only as needed.
Keep all existing signatures, shaping, shaders, upload, painter, build tasks
and dependencies unchanged. Keep handoffs under `text/styled-docs/`.

```odin
Color_Run :: struct {from, to: int, rgba: [4]f32}

rasterize_styled :: proc(
    bm: ^Bitmap, line: ^Line, rgba: [4]f32, runs: []Color_Run,
    scale: [2]f64, allocator := context.allocator,
) -> Error
```

## Logical ownership of color

Offsets count bytes in the exact UTF-8 display string owned by `line.text`.
The editor maps document ranges through expansion and wrapping before calling.
A run replaces all four straight RGBA components on [from, to). The default
fills every gap, including both ends. A transparent override hides ink.
A transparent default still permits opaque runs.

The following are proposed boundary and conflict policies.

- Require sorted, disjoint, nonempty ranges with 0 ≤ from < to ≤ byte length
  and previous.to ≤ from. Adjacent colors may differ. Reject a reversal,
  duplicate, overlap, empty interval, out-of-bounds or interior UTF-8 byte
  with `.Bad_Input`. Check membership in the scalar byte prefix table exactly.
  Flooring a conversion alone would silently accept a continuation byte.
- A safe grapheme takes the color at its first byte. Equivalently project
  both valid endpoints **up** to the first logical stop at or after them.
  Drop projected empty intervals. A mark-only range in decomposed
  `e\u0301` disappears, while [0,1) covers the base and mark. This projection
  is specific to color. Preserve the existing floor behavior for caret queries.
- A single native glyph is indivisible. Use its Core Text source index,
  mapped back to the preceding safe stop, even when a ligature spans several
  stops. A boundary inside that ligature cannot split its ink or change its
  advance. All glyphs mapped to the same safe stop inherit one style,
  including fallback pieces. No x-coordinate inference at bidi boundaries.

## Validation and lifetime

Follow `line.odin`, `index.odin` and `raster.odin`. Borrow a stable initialized
Line and immutable slice for the synchronous call. The caller serializes use,
supplies a distinct zero or destroyed Bitmap and keeps the allocator alive
through destruction. Never shallow-copy an owning Line or overwrite live pixels.

1. For nil or empty runs delegate directly to `rasterize`, preserving its
   exact output, errors and allocation behavior. Otherwise reject nil output
   or line with `.Bad_Input`, an unready line with `.Not_Ready`. Require
   finite normalized components in [0,1] and finite scales in (0,64] per axis.
2. Validate the default and every supplied range and color before any successful
   shortcut, including invisible or subsequently collapsed ranges. Compare
   endpoints before subtraction, indexing or conversion. More ranges than
   scalars cannot be valid. Reject that count before allocating. A nonempty
   range list on empty text is invalid.
3. If the effective partition is uniform, use `rasterize` with that color.
   All-zero effective opacity gives the usual successful empty bitmap with
   scale and allocator. Preserve ordinary whitespace and padding behavior.
   Never crop to the visible colors.
4. Use the supplied allocator for temporary arrays and output. Check counts,
   products and cumulative scratch sizes before allocation. Return `.Too_Large`
   for exceeded bounds, `.Allocation` for failed allocations, `.Native` for
   missing required native objects and `.Inconsistent_Ranges` for impossible
   native mappings. Treat Get references as borrowed through Line lifetime.
   Balance every Create/Copy. Release contexts before backing storage.
   Unwind scratch on every exit and reset partial output with `bitmap_destroy`
   on error. No stored pointers into runs, global cache or retained scratch.
5. The bitmap survives destruction of the line and input storage. As reviewed
   in `painter.odin`, `upload` is synchronous and copies placement metadata.
   Destroy the bitmap after upload. Keep the immutable sprite and device
   resources alive through command completion, then destroy sprite, painter
   and renderer in dependency order.

## One raster and one sprite

`make_ct_line` sets the foreground from the context. Keep the original
`ct_line`, font attributes, metrics, index tables, stops and both affinities.
Do not create attributed substrings, reshape tokens, edit the line or
reconstruct advances. A caret interval is not a rectangular ink mask.
Overhang, zero-advance marks and reordered glyphs can cross such rectangles.

1. Share the ordinary ink measurement, allocation and transform. Union
   `CT.LineGetImageBounds` with typographic bounds, round outward at the
   actual independent scales, invert y and pad one pixel. Preserve finite
   checks, absolute edge limit below 1e7, `MAX_BITMAP_DIM`, checked stride
   and `MAX_BITMAP_BYTES`. Use one zeroed top-down premultiplied BGRA8
   destination, DeviceRGB, grayscale antialiasing, no LCD smoothing.
   Translate by (−left, height + top), then scale as in `rasterize`.
2. Walk `CT.LineGetGlyphRuns` in native drawing order. For each nonempty
   native run obtain its glyph count and string indices once. Use
   `CT.RunGetStringIndices` into reusable storage when the direct pointer is
   nil. Check signed indices before conversion. Require a source unit inside
   the line and an exact scalar start, never an end sentinel or low surrogate.
   Binary search `line.stops` by UTF-16 predecessor, then the sorted color
   ranges by stop byte. The last start ≤ that byte wins only below its end.
   This implements the projection without materializing projected ranges.
   Repeated, descending and nonmonotone indices are legal.
3. Coalesce maximal neighboring glyphs of equal effective RGBA within each
   native run. Issue `CT.RunDraw` for each visible **glyph** subrange in the
   same bitmap context. Pass positive counts only. Restore graphics state,
   identity text matrix and pen zero for each call. Use the original run's
   line-relative positions, including the first glyph of a nonzero subrange.
   Verify that placement against `CT.LineDraw` on device. Never accumulate
   widths, snap individual glyphs or sort draws by color. These are CPU
   operations over disjoint shaped glyphs, with no token raster surfaces.
4. Set opaque foreground RGB so intrinsic color glyphs retain native colors.
   For common opacity draw opaque and apply the existing rounded byte
   multiplier once after flush and release. For varying opacity set
   `CG.ContextSetAlpha` per span, skip zero and omit the final multiplier.
   This applies opacity to intrinsic emoji too. Composite overlapping ink
   in native order with premultiplied source-over. Different opacities can
   expose underlying ink, so multiplying the finished image by a column
   alpha would be incorrect. Require B,G,R ≤ A throughout the output.
5. Return one ordinary Bitmap. Use one existing upload and one Draw for a
   visible line through `encode` or `encode_composite`. Preserve snapped
   baseline, signed bearings, original texel origin, clip, stale-scale
   checks, batching and One/OneMinusSourceAlpha blending. Empty sprites
   remain textureless. No extra GPU draws, passes or production readback.

For R ranges, S scalar prefixes, K stops, N native runs, G glyphs and P
pixels, budget O(R log(S+1) + N + G(log(S+1) + log(K+1) + log(R+1)) + P)
host work plus native glyph painting. Inspect each glyph once for style,
with at most G nonempty native paint spans. Use O(1) extra mapping storage
on the pointer path or one checked buffer sized to the largest native run
by a count prepass. Bound fallback bytes by `MAX_BITMAP_BYTES`. No
per-color bitmap, repeated full-line draw, per-glyph range scan or
allocation per fragment. Count operations in tests to detect regressions
independently of machine speed.

## Raven proof boundary

In `text/Styled.lean` model strictly increasing natural byte stops containing
0 and length L. Define ceilStop(x) for x ≤ L as the least stop ≥ x.
Prove existence, bounds, monotonicity and fixation of stops, hence
idempotence. For every stop s prove

    ceilStop(a) ≤ s < ceilStop(b)  ↔  a ≤ s < b

for valid a ≤ b ≤ L. Lift to sorted disjoint lists by induction. Projection
and removal of empty spans preserve order, disjointness and the unique
matching run or default at each stop, including adjacency and L. Relate
predecessor lookup to this specification with a linear oracle in Odin.
Signed validation precedes this model. `Index.lean` covers scalar conversions.
The proof assumes valid stops and does not certify native glyph indices,
raster coverage or Metal. The pinned `vendor/raven/cli/lean.odin` prove path
compiles with warnings as errors and audits axioms. Use no placeholders
or added axioms.

## Acceptance matrix for text/styled_test.odin

| Case | Required evidence |
| --- | --- |
| Compatibility | Compare nil, empty, identical adjacent and full-line uniform styles to ordinary rasterize byte for byte, including geometry, scale, padding and empty results. Include spaces, NUL and trailing whitespace. |
| Color and coverage | Use separated asymmetric glyphs with leading, interior and trailing gaps, adjacent red and blue, transparent overrides, zero default and visible overrides. Compare equal-opacity alpha masks and bearings to an ordinary full-line reference at every pixel. Check nonempty ink in each expected region against independently colored uniform references, including antialiased edges. Require exact masks for opaque text and allow at most one byte for opacity rounding. |
| Shaping | Exercise Japanese with Latin fallback, decomposed accents, flags, skin tones, ZWJ emoji, mixed Hebrew/Latin, Arabic and a confirmed ligature with an internal boundary. Snapshot line identity, metrics, all stops, both affinities and hit tests before and after. Compare masks to unmodified shaping. Verify RTL colors in visual order, whole-cluster ownership, native multicolor emoji RGB and scaled alpha. Include a real split within one native run to detect a reset glyph origin. |
| Mapping | Exhaust short strings and randomized legal ranges against a linear first-byte oracle. Include collapsed endpoints, touching ranges, surrogate pairs and synthetic repeated, descending and invalid native indices. Check transparent and default cases separately. |
| Adversarial input | Exercise nil and destroyed owners, min/max int, negative, reversed, empty, overlapping, unordered, duplicate, past-end and continuation-byte ranges. Include a bad last record after valid ones, NaN, infinities, out-of-range channels, zero, negative and above-64 scales and oversized geometry. Assert exact error, zero output and unchanged inputs. |
| Ownership and cost | Fail each allocator call in turn including forced index-copy fallback. Track live bytes through repeated destruction and reuse. Release source before upload and bitmap before rendering. Alternate thousands of one-scalar styles within bitmap bounds, including repeated colors and marks. Assert bounded lookup counts, scratch, one destination and no per-style pixel sweep. |
| Real offscreen Metal | At 1×, 2× and fractional scale (include 1.25× by 1.5×), derive scale from actual target extents and rerasterize. Render mixed-script fixtures with one uploaded sprite over transparent and known opaque backgrounds, fractional pens, negative bearings and clips through ink. Compare standalone and composite output, including untouched pixels and translucent overlap. |

Reuse `gpu_test.odin` offscreen fixtures, private targets, aligned blit and
completion checks. Readback belongs only in tests. Require Completed before
inspection. Compare every active BGRA channel with independently placed
premultiplied source + destination × (1 − source alpha) within two byte
values. Check known colors against baseline references as well, since a
model fed the styled bitmap alone cannot detect a wrong style. Report first
mismatch and maximum delta. Missing Metal access cannot pass.

## Verification handoff

Design only. Neither focused check has run for this stage. Run in the
foreground from the checkout root after implementation with the local
Raven built by `mise run build:raven`. Capture complete stdout and stderr
and record the actual final exit status for each command.

| Command | Planned log | Status |
| --- | --- | --- |
| `odin test text -vet -out:.raven/styled-tests` | `.raven/styled-tests.log` | Not run |
| `.raven/raven lean prove text/Styled.lean` | `.raven/styled-lean.log` | Not run |

An incomplete log or pending process leaves the check open. The coordinator
owns integration and the full suite. No GUI launch is required.
