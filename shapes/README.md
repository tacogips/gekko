# Ordered analytic shapes for Gekko

Use one zeroed `Painter` per independently reusable frame buffer. Initialize
it with a live renderer. Keep both at stable addresses. The painter owns its
pipeline and shared buffer. Never copy a live painter.

Upload the complete ordered slice of `Inst` records during preparation.
An upload replaces the logical record count, including an empty upload.
Reusing unchanged contents needs no upload. After submission, wait for the
frame owner to retire every active use before uploading again or destroying
the painter. An abandoned command must never be committed later.

The host owns the command and supplies an active single-sample BGRA8 render
encoder with a full viewport and scissor. Call `emit` for each nonempty span
in paint order. The base index selects the first instance in the same buffer.
This allows text or path passes between spans. Each call binds the pipeline,
vertex buffer at slot 0 and constants at slot 1. It leaves viewport and scissor
unchanged. Restore any state changed by other painters before the next span.

## Record convention

Supply finite pixel coordinates with top-left origin and positive extents.
The caller computes `box` as the visible raster extent including antialiasing
fringe, and `clip` as the integer half-open pixel bounds. Both use left, top,
right, bottom. Supply straight RGBA in [0,1]. Set `meta.x` to the numeric
`Shape` tag and unused fields to zero.

| Shape | a | b |
| --- | --- | --- |
| Fill | corner radius | rectangle edges |
| Border | corner radius, inner stroke width | rectangle edges |
| Round_Line, Butt_Line | start x, start y, end x, end y | half width |
| Arc | center x, center y, radius, half width | start angle, sweep in radians |
| Shadow | corner radius, falloff half width, offset x, offset y | shadow rectangle edges |

## Panels

`panel_records` turns a `Panel` (rectangle, radius, border, fill, border
color and optional `Drop_Shadow`) in logical points into at most three records:
shadow, fill, border. Outer edges and the border width land on device pixels at
any scale. The panel is cut out of its own shadow, so a translucent panel is
not darkened by it. Append the records to the same list as other shapes, then
`upload` and `emit` as usual. The shadow falloff is a smoothstep, not a
Gaussian. Colors and sizes always come from the caller.

Run `mise run test:shapes` on macOS. Lean checks the integer span and growth
bounds. The native test checks the storage and shader ABI through a nonzero
base index, clipped pixel readback, failed spans and buffer reuse.
