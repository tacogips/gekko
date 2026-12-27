# Metal implementation record

Run `mise run test:metal` with a Metal device and initialized submodules.

## Files (all under `metal/`; `ui/` untouched)

| File | Role |
| --- | --- |
| `geometry.odin` | `Rect`, `Quad`, `Pixel_Box`, validation, `edge_to_pixel`, `quad_pixel_box`, NDC helpers. No Metal types. |
| `shaders.metal` | MSL `quad_vertex` / `quad_fragment`, embedded with `#load`. |
| `renderer.odin` | `Renderer` (Empty/Ready/Draining), `renderer_init`, `renderer_destroy`, their checked forms, `renderer_release_drained`, `encode_quads` (the one shared pass encoder), `Quad_Constants` with `#assert` on size 32 and offsets 0/16. |
| `geometry_test.odin` | CPU tests: empty/disjoint clips, touching edges, negative origin, NaN/inf/overflow, color range, center ties, brute-force pixel-center comparison at four scales, NDC. |
| `gpu_test.odin` | Offscreen readback: private BGRA8Unorm target, `encode_quads`, blit to shared buffer, wait, require `Completed`, compare bytes. Covers 2x, 1x, new odd 13x7 target, empty list, reversed order, translucent clear (alpha 191, not 255). |
| `demo/main.odin` | Demo on `window.run` with init, draw and close hooks and the `--smoke` script; the window package owns submission and drain. `demo/demo_test.odin` runs the hooks on the fake backend. Not launched by build/test. |
| `Geometry.lean` | Proofs of interval facts (partition, disjointness, in-range, intersection, monotone clamp) using only `omega`/`unfold`. |

## Integration

```odin
import gm "path/to/gekko/metal"
r: gm.Renderer
status, err := gm.renderer_init_checked(&r)
defer delete(err)
if status != .Ready { /* report err, exit */ }
// After every submission that uses `r` has been committed. If the drain cannot be established
// `r` keeps its references: keep `r` and whatever that work uses alive and retry.
defer if !gm.renderer_destroy_checked(&r) {
	// report, and end the process or keep the owner reachable
}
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

## Correction pass (responds to `review.md`)

See [test evidence](tests.md) for runtime checks.

### Findings resolved

| # | Change |
| --- | --- |
| 1 | (history, superseded by `window.run`) `demo/main.odin`: `App` stores `window_delegate` (+1 from `window_delegate_register_and_alloc`). `startup` nil-checks window, view and delegate. `teardown` is idempotent and nil-safe: pause, `MTK.View_setOdinDelegate(view, nil)`, `window->setDelegate(nil)`, `setContentView(nil)`, drain GPU, `renderer_destroy`, then release delegate, view and window (reverse creation order). On any startup failure `run_app` still calls `teardown`. |
| 2 | `stop_loop` pauses and detaches the view, calls `stop`, then posts an `ApplicationDefined` event at the queue start so `run` returns. It is used by `fail` and `windowWillClose`. |
| 3 | A reference-counted completion block (`gpu_completed`) is added to every command buffer before commit. It records Completed/failed counts and the first `NSError` text atomically in a static `Gpu_Stats` and captures no frame memory. The main thread reports it in draw, in the smoke timer and at teardown. The demo no longer retains command buffers or polls `status()`. Nil/zero-extent drawable textures, non-positive bounds or non-finite bounds skip the frame instead of failing. Teardown waits until `finished == submitted` (5 s bound) before freeing the block. |
| 4 | `renderer_init`, `renderer_destroy` and `encode_quads` open an `NS.scoped_autoreleasepool()`. All allocations are nil-checked, including the shader string and pipeline descriptor. **Error ownership:** `renderer_init` returns `""` or a heap string from `allocator` that the caller `delete`s (every failure path, including "already initialized"). `encode_quads` returns only static literals, never freed. The diagnostic is optional: it is empty when its own allocation fails, so success is `renderer_init_checked` returning `.Ready`. A caller of the string-only form must see that the renderer is non-nil and `.Empty` before the call and `.Ready` after it; empty text or a Ready renderer alone proves nothing. `renderer_destroy_checked` returns false and retains every reference in `.Draining` when the teardown fence is missing or not Completed. After the void `renderer_destroy` the renderer is retired only if it is `.Empty`. `renderer_release_drained` releases without a fence and requires that no submission can still be in flight. `hooks.odin` holds thread-local test seams for init and fence failures. API signatures are unchanged for `bridge/`. |
| 5 | See `tests.md` (negative tests, ordering through skipped quads, stride guards, unused parameters). `Geometry.lean` header comment corrected. |

### Smoke mode

`.raven/metal-demo --smoke` (default launch stays interactive; unknown arguments exit 2). A 50 ms main-thread timer drives the scenario and a 20 s deadline:
1. wait for a presented frame whose command buffer completed on the GPU;
2. `setContentSize` 640x480 pt;
3. wait for a committed frame with a different pixel size, then for all submissions up to it to finish without error;
4. `window->close()`, which stops the loop. Exit 0 only if every step was observed. Failure, GPU error or timeout exits 1 with a diagnostic.

Run `mise run smoke:metal` to open the self-closing demo window.
