# Gekko

Native Odin UI toolkit for Emaki and Bukko. Targets Odin dev-2026-12.

Gekko currently targets macOS only, with AppKit and Metal.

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
