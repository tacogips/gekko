# Metal implementation record

Run `mise run test:metal` with a Metal device and initialized submodules.

## Files (all under `metal/`; `ui/` untouched)

| File | Role |
| --- | --- |
| `geometry.odin` | `Rect`, `Quad`, `Pixel_Box`, validation, `edge_to_pixel`, `quad_pixel_box`, NDC helpers. No Metal types. |
| `shaders.metal` | MSL `quad_vertex` / `quad_fragment`, embedded with `#load`. |
| `renderer.odin` | `Renderer` (Empty/Ready/Draining), `renderer_init`, `renderer_destroy`, `encode_quads` (the one shared pass encoder), `Quad_Constants` with `#assert` on size 32 and offsets 0/16. |
| `geometry_test.odin` | CPU tests: empty/disjoint clips, touching edges, negative origin, NaN/inf/overflow, color range, center ties, brute-force pixel-center comparison at four scales, NDC. |
| `gpu_test.odin` | Offscreen readback: private BGRA8Unorm target, `encode_quads`, blit to shared buffer, wait, require `Completed`, compare bytes. Covers 2x, 1x, new odd 13x7 target, empty list, reversed order, translucent clear (alpha 191, not 255). |
| `demo/main.odin` | AppKit window + MTKView, `MTK.View_setOdinDelegate`, per-frame autorelease pool, present once, commit once, no CPU wait in draw. Not launched by build/test. |
| `Geometry.lean` | Proofs of interval facts (partition, disjointness, in-range, intersection, monotone clamp) using only `omega`/`unfold`. |

## Integration

```odin
import gm "path/to/gekko/metal"
r: gm.Renderer
if err := gm.renderer_init(&r); err != "" { /* report, exit */ }
defer gm.renderer_destroy(&r)
// per frame, back to front; clip = ancestor intersection (viewport if unclipped)
quads := []gm.Quad{{bounds = {...}, clip = viewport, rgba = {r, g, b, a}}} // straight, [0,1]
ok, err := gm.encode_quads(&r, cmd, rpd, logical_w, logical_h, quads)
// caller then presents/commits (window) or appends a blit (tests)
```

Coordinates are logical points, origin top left, Y down. Do not apply backing scale; it is
derived from the attachment texture size. `[]Quad` is borrowed only during `encode_quads`.

## Native lifecycle

The demo uses vendor:darwin/AppKit and MetalKit. AppKit resizes its content
view. Pause and detach the view delegate before tearing down the renderer.
Inspect the final submission status at shutdown. The offscreen tests run
without opening an AppKit window.
