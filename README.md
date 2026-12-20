# Gekko

Gekko is a GPU-accelerated UI framework for Odin. Use it directly to build
an application or as the foundation for a widget toolkit. The current
backend targets macOS with AppKit and Metal on Odin dev-2026-12.

## Framework boundary

- [`layout`](layout/design.md) measures rows, columns and leaves, distributes
  space and snaps edges to device pixels. Call `layout.update` with reusable
  scratch and result buffers. A failed update preserves the previous layout.
  Run `mise run test:layout` to check the implementation and its formal models.
- `ui` records a scene, resolves hits and routes focus and pointer capture.
  `window` owns the native event loop and presentation. `ime` connects
  platform text input to application state.
- [`status_item`](status_item/media/design.md) manages macOS menu bar items,
  paired 1× and 2× images, tooltips and menu actions. Hosts can poll for
  events or dispatch a callback. See the [accessory app](status_item/example/main.odin)
  and run `mise run test:status-item` to check the lifecycle and image updates.
- [`scene_paint`](scene_paint/design.md) draws a committed UI scene and its
  ordered, clipped text labels in one render pass. Window presentation and
  offscreen capture share the same rendering path. See the
  [consumer example](scene_paint/consumer/main.odin) and run
  `mise run test:scene-paint` to verify the painter.
- `gpu`, `text`, `paths`, `shapes` and `images` provide drawing operations.
  The Metal implementation lives inside Gekko. Consumers should use
  Gekko operations on borrowed handles and leave native calls to Gekko.
- A toolkit can build reusable controls, editing surfaces and interaction
  policies on top. Applications choose their own components and data model.
  Neither a toolkit nor a specific application is required to use Gekko.

[GPUI](https://gpui.rs/) is the reference for the framework's scope.
The longer-term goal includes state-driven views and invalidation.
Today callers can build scenes explicitly. The examples below describe
the APIs available now.

## Metal renderer

The first package draws ordered, clipped RGBA rectangles through a Metal
render pass. It includes a resizable AppKit demo and offscreen readback tests.
The demo and tests use the same embedded Metal shader and encoder.

On a Mac with a Metal device, Xcode tools and mise, run the following from
the repository root.

```sh
git submodule update --init --recursive
mise install
mise run test:metal
.raven/metal-demo
```

The test task builds the demo without opening it. It also runs the CPU
and GPU tests and audits the Lean interval and paint-order model using
the pinned Raven submodule. See [the renderer contract](metal/design.md).

## Scene and input

The `ui` package records clipped commands in paint order and routes
pointer capture and keyboard focus by window-local ID. See the
[scene contract](ui/design.md) and [ownership rules](ui/implementation.md).

Run `mise run test` to test the renderer and scene together. For separate
checks use `mise run test:ui` or `mise run verify:scene`. The optional
`mise run smoke:metal` opens a window and tests presentation, resizing
and shutdown on the local GPU.

## AppKit interaction and text

The [bridge](bridge/design.md) projects the committed scene into Metal
quads. Run `mise run smoke:bridge` for a native focus and drag check.
The demo sends events only to its own view and closes after GPU completion.

The [text package](text/design.md) shapes single lines with CoreText and
composites premultiplied glyph textures through Metal. Run `mise run test:text`
for layout, Unicode indexing and GPU readback checks.

## GPU design

Gekko targets the interactions and visual behavior needed by its clients.
Its Odin API and data layout can evolve independently of GPUI. The
[instanced Metal pass](metal/batching.md) streams visible quads in paint
order from a bounded array. [Run the paired benchmark](metal/batch-tests.md)
with `mise run bench:quads`.

Use [text.encode_composite](text/composite-design.md) for background quads
followed by text in one render pass. Run `mise run bench:composite` for the
paired workloads and see the [device checks](text/composite-tests.md).

## Metal video transfers

Run `mise run verify:copy-stalls` on a Mac with a Metal device. This check
also runs in `mise run test`. It compares direct imports and software uploads
using the same 1080p image. The task prints a Raven evidence directory.
Open its `verify.log` and follow the `Evidence` line to `summary.md` and
`report.json`. For a slow frame, compare the upload, wait and GPU times on
that frame. GPU work can overlap the wait. The check validates accounting
and image equality without a machine-specific latency threshold.

## Offscreen surfaces

Use [surface](surface/implementation.md) to render into a reusable color
target and composite it into a borrowed window pass. The caller owns
frame scheduling and decides when a target is safe to reuse. Gekko owns
allocation, encoding, submission of the producer and pixel probes.
Run `mise run test:surface` to verify geometry, lifetime and GPU readback.

## AppKit text input

The [IME adapter](ime/design.md) installs NSTextInputClient on a native
view subclass. Run `mise run test:ime` to exercise composition, native
selectors, UTF-16 conversion and model replay.

## Native window

The [window package](window/design.md) hosts a MetalKit view with
on-demand drawing and GPU completion tracking. Run `mise run test:window`
for windowless checks and `mise run smoke:window` to open, exercise and
close the demo in an interactive macOS session.

For a menu bar app, use [`window.run_resident`](window/resident.odin)
on the main thread after creating the accessory application. The turn
callback pumps the app's event source with a positive wait. It can open
one window, close it and open another without removing the status item.
Keep each window's hook context alive through its `Ended` notification.
During `Draining`, the window is unavailable while pending work finishes.

See the [external consumer](tests/resident_window/consumer/main.odin)
and run `mise run verify:resident-window` for the native lifecycle tests,
Lean checks and Quint replay.

## Metal vector paths

The [paths package](paths/design.md) fills and strokes line segments,
quadratic and cubic curves. It supports nonzero and even-odd fills,
dash patterns, caps, joins and rectangular clipping. The fragment shader
evaluates 16 coverage samples per pixel from edge lists grouped by band.

Initialize a painter with `painter_init` and call `prepare` when geometry,
style or the target changes. Reuse each prepared path across draws with
different clips and colors. Use `emit_paths` inside an existing single-sample
BGRA8Unorm pass with the full viewport. Rebind your pipeline after visible
draws. Use `encode_paths` for a separate clear-and-store pass. The caller
commits and presents the command buffer. Release prepared paths with
`prepared_destroy`, then the painter with `painter_destroy`.

Run `mise run test:paths` on a Metal-capable Mac for the Raven proof audit,
geometry tests and offscreen comparisons with a CPU reference.

### Filled triangles

`ui.add_triangle` submits a solid fill in the current frame. Vertices use absolute
logical view coordinates, with the origin at the top left. Colors use straight RGBA.
For a canvas embedded at `(x, y)`, add that origin to each vertex and use the
clip stack to restrict painting:

```odin
ui.begin_frame(&window, {0, 0, width, height})
ui.push_clip(&window, {x, y, canvas_width, canvas_height})
ui.add_triangle(&window, {x + 4, y + 4}, {x + 40, y + 4},
                {x + 4, y + 40}, {1, 0, 0, 1})
ui.pop_clip(&window)
scene, err := ui.commit_frame(&window)
```

Check the returned frame errors in production. Fills paint in submission order;
labels paint afterward. Degenerate triangles produce no paint. A triangle can be
accepted into a scene but rejected at capture or draw if its coordinates cannot be
represented safely for that target extent.
