# Ordered quad instancing

This design changes how the macOS Metal pass submits solid quads. It groups
consecutive visible fills into draws of up to 127 instances. The observable
contract is the same pixel coverage and source-over result as painting each
visible quad separately in input order.

## Pass and visibility

Keep `encode_quads` usable with its existing arguments, default clear color and
`(ok, err)` result. Have it delegate to a shared encoder with an optional
caller-owned stats pointer. Both paths use the same validation, static error
strings and command stream. The caller still owns submission and presentation.

Snapshot attachment dimensions once. Clear once, set the pipeline and viewport
once, and end the encoder once. Even an empty or entirely skipped input must
store the clear color. A batch boundary never starts a new render pass.

Walk the slice once in paint order. Use `quad_pixel_box` unchanged for every
input. It rejects invalid geometry or color, zero alpha, empty intersections
and boxes covering no pixel centers. It intersects bounds, clip and viewport
in logical space, then rounds each edge with
`clamp(ceil((edge / logicalExtent) * pixels - 0.5), 0, pixels)`.
Convert the resulting half-open pixel box with `ndc_x` and `ndc_y`, retaining
the Y flip. A rejected quad consumes no slot and never triggers a flush.
Do not sort, group by color or discard occluded fills.

## Record layout and lifetime

Use one local `[127]Quad_Constants` array per encoding call. Assert the Odin
layout at compile time. Each record has 16-byte alignment and 32-byte stride.

| Offset | Odin field | MSL field | Contents |
| ---: | --- | --- | --- |
| 0 | `rect: [4]f32` | `float4 rect` | left, top, right, bottom in NDC |
| 16 | `color: [4]f32` | `float4 color` | straight RGBA |

Assert that the array occupies 4,064 bytes, strictly below 4,096. A 128th
record would reach the limit. Keep the count outside the payload. Pass the
array by address to any flush helper. Metal copies the inline bytes during
`setVertexBytes`, so the next batch can immediately reuse the stack storage.
Batching needs no per-frame heap allocation, persistent GPU buffer or global
mutable state.

## Append and flush

Start with `count = 0`. For each visible quad, write both fields to
`batch[count]`, increment the count, then flush immediately if it reaches
127. After the loop flush only if the count is positive.

For each flush, let `n` be the current count. Issue these two calls in order,
including for a single instance.

```odin
bytes := ([^]byte)(&batch[0])[:n * size_of(Quad_Constants)]
enc->setVertexBytes(bytes, 0)
enc->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(n))
```

The overloads in `.raven/bindings/Metal/MTLCommand.odin` select the byte
slice helper in `Metal_extras.odin` and the draw selector ending in
`instanceCount:`. The helper forwards the slice length in bytes. Reset the
count to zero after accounting for the draw. Entries beyond the live prefix
are never uploaded or addressed, so the array needs no clearing between draws.

In `quad_vertex`, bind `constant QuadConstants *records [[buffer(0)]]` and
read `records[iid]` using `uint iid [[instance_id]]`. The draw has no base
instance offset, so each batch starts at zero. Each instance generates its
own strip with vertex IDs 0 through 3 selecting TL, TR, BL, BR. For every
`iid < n`, the record ends at byte offset `32 * (iid + 1) <= 32 * n`
exclusive.

Keep the fragment color unchanged. On single-sample BGRA8Unorm, use additive
blending with source factors SourceAlpha for RGB and One for alpha, and
OneMinusSourceAlpha for both destination factors. For source alpha `a`,
the result is `src.rgb * a + dst.rgb * (1 - a)` and `a + dst.a * (1 - a)`.
Instance order within a draw and draw order across flushes preserve paint
order for overlapping translucent fills.

## Invariants and proof plan

Let `V` be the ordered list obtained by filtering and converting the input
prefix processed so far. Let `D` be the list of submitted batches and `P`
the live prefix of the stack array. At each loop boundary,

- `flatten(D) ++ P = V`, including duplicates.
- Every batch in `D` has length 127 and `0 <= len(P) < 127`.
- The next append index is in bounds. Only the transient state immediately
  before a full flush can have 127 live records.

Model the loop in `metal/Batch.lean` over optional records. Induct on the
input, leaving the state unchanged for a skip and appending one record for
a hit. Moving a full prefix to the end of `D` preserves concatenation.
Finalization moves a nonempty tail once. Prove that flattening the result
equals the ordered visible list, every submitted length lies in `1..127`,
and each payload is strictly below 4 KiB. The model covers sequence and
size bounds. Device readback checks the shader, layout and blending.
Run `.raven/raven lean prove metal/Batch.lean` for compilation and axiom audit.

## Counters and acceptance cases

Zero caller-provided counters before validation. At the actual upload add
`len(bytes)` to the byte total. At the actual draw add one draw and `n`
visible instances. Use 64-bit totals. A nil pointer disables accounting.
These per-call values describe encoded commands, independent of GPU completion.
Use `ceil(V / 127)` draws and `32 * V` bytes for an independent test oracle,
where here `V` denotes the visible count.

| Visible | Instances per draw | Draws | Uploaded bytes |
| ---: | --- | ---: | ---: |
| 0 | none | 0 | 0 |
| 126 | 126 | 1 | 4,032 |
| 127 | 127 | 1 | 4,064 |
| 128 | 127, 1 | 2 | 4,096 |
| 398 | 127, 127, 127, 17 | 4 | 12,736 |

Test empty and all-skipped passes. Insert invalid, transparent, clipped and
subpixel misses immediately before and after visible fill 127 and at later
boundaries. Counts and pixels must match the same scene without those misses.
Use distinct pixel locations for filler quads so omissions remain visible.
Give fills 127 and 128 (one-based) a shared region with half-alpha red then
half-alpha blue over transparent black. Expect approximately RGBA
`(64, 0, 128, 191)`. Keep later fills off that region so a reversed pair or
replayed stale tail remains detectable.

Compare every device pixel against the unbatched CPU loop in
`gpu_matches_cpu_model` using its two-code-value channel tolerance. Include
fractional scaling and a short final batch. Record verification results,
exit statuses and complete log paths in `metal/batch-tests.md`. These are
expected counts and test criteria, with no frame-time claim.
