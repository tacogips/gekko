# Ordered video composition on Metal

The former Emaki workspace pinned gpui-pre 0.3.14. These notes reference the
published crate sources inspected locally. They identify implementation
choices to test in Gekko. No new runtime dependency is required.

## Source paths

* [gpui-pre-apple 0.3.14](https://docs.rs/crate/gpui-pre-apple/0.3.14/source/src/metal_renderer.rs)
  (Zed f126950), lines 511–617, 759–886 and 1237 onward. Interactive draw
  commits without waiting for GPU completion. Transaction presentation waits
  for scheduling. A completion block retains surface textures and returns
  instance buffers. Batches share an encoder. The surfaces pass binds its
  pipeline and instance buffer outside the per-surface loop. Its two-plane
  YUV conversion is specific to that source format. Gekko consumes BGRA.
* [gpui-pre 0.3.14](https://docs.rs/crate/gpui-pre/0.3.14/source/src/scene.rs),
  BatchIterator at line 592 merges ordered primitive streams. For overlapping
  translucent layers texture or pipeline sorting can change the result.
* [GPUI 0.2.2 Blade renderer](https://docs.rs/crate/gpui/0.2.2/source/src/platform/blade/blade_renderer.rs),
  lines 643–918. The draw path shares passes across compatible batches,
  submits, tags instance storage, waits on the previous sync point, then
  records the new one. This is a separate backend from the pinned Apple path.
* [blade-util 0.3.0](https://docs.rs/crate/blade-util/0.3.0/source/src/belt.rs),
  alloc and flush at lines 48–134. Reuse requires sufficient capacity and
  a completed sync point. The [Blade Metal backend](https://docs.rs/crate/blade-graphics/0.7.1/source/src/metal/mod.rs)
  at lines 600–620 commits on submit and can check completion with a zero
  timeout. Its positive timeout polling sleeps in millisecond increments.
  Gekko already has nonblocking ticket observation and a bounded staging pool.
  Keep those bounds and handle terminal GPU errors explicitly.

## What to measure

The interactive Gekko window already installs a completion handler before
commit in window/backend.odin. The synchronous wait in the Emaki region
benchmark measures a complete depth-one cycle. Removing that wait from one
arm would shift work outside the sample. Gekko pixel_buffer.draw and
draw_region already share draw_impl, the same fragment shader, and the
same encoder setup for identical rectangles. The sign of the difference
between their medians changed between two M4 runs. That evidence does not
justify another full-frame pipeline.

For N visible layers on one initialized target, encode_draw currently opens
N Load/Store passes even on a shared command. Compare with one ordered
encoder, N primitives and pipeline changes only when the alpha mode
changes. Count encoders and binds separately from GPU time. A pass saved
is measurable without assuming a fixed amount of device memory traffic.
Retire each ticket independently even when several tickets refer to one
command. Require no draw on a rejected batch and preserve invisible tickets
for caller cancellation. Keep renderer and texture details inside Gekko.
