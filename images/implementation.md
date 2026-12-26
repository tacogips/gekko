# Image painter implementation

Implements the approved `images/design.md`. Package `gekko_images` (import alias `images`),
macOS Metal only, Odin dev-2026-12. Its only local import is `../metal`.

## Verification

Run `mise run test:images` on a Mac with a Metal device. See [tests](tests.md)
for measured coverage and [review](review.md) for the independent audit.

## Files

| File | Role |
| --- | --- |
| `types.odin` | public `Error`, `Painter`, `Stats`, `Alpha`, `Draw`, private `Image_Constants` (32 bytes, align 16). |
| `upload.odin` | `upload_rgba8`, private `upload_layout` (pure checked arithmetic), private `Hook`. |
| `plan.odin` | private pure guards (`identity_guard`, `device_guard`, `dims_ok`), texture compatibility, scale, `clip_valid`, `sampling_box`, `plan_draw`. |
| `painter.odin` | `painter_create/destroy`, `validate_draws`, `emit_draws`, shared `begin_check` and `check_draw`. |
| `images.metal` | embedded shader (`#load`), unclipped flat sampling box, `mip_filter::none`. |
| `Decisions.lean` | executable decisions, theorems and vector emission. |
| `images_test.odin`, `vectors_test.odin` | same-package tests and the Lean vector driver. |
| `consumer/main.odin` | external consumer: real offscreen Metal readback with an independent CPU oracle. |
| `check.py` | acceptance gate. |

## Decisions

* **One shared check path.** `emit_draws` runs the whole `validate_draws` sequence first
  (`begin_check` then `check_draw` for every entry, including invisible and last ones) and
  only then walks the draws a second time. The second pass recomputes the pure `plan_draw`
  alone: preflight already accepted the immutable sources, so no texture property is read again
  and no state or stats are touched on error.
* **Opaque identity guards.** `identity_guard` and `device_guard` take `rawptr` identities, so
  tests and Lean vectors drive every ordered combination without native objects. Production
  passes the real pipeline, encoder, target and device pointers.
* **Coverage delegated.** `plan_draw` builds a `metal.Quad` with an opaque dummy color and
  calls `metal.quad_pixel_box`; the zero clip extent short-circuit sits after all validation
  and before delegation. Sampling is the f64 product of the unclipped bounds narrowed to f32;
  nonfinite, out-of-range or zero/subnormal extents are `Bad_Input` even behind a zero clip.
* **Shader.** Same strip order and UV formula as the reference `image.metal`, except the strip
  covers the integer coverage box (NDC from `metal.ndc_x/ndc_y`) and the flat box carries the
  unclipped sampling rectangle. Blend: Add, source alpha `One`, destination `OneMinusSourceAlpha`
  for RGB and alpha; source RGB `SourceAlpha` (straight) or `One` (premultiplied).
* **Library options.** `newLibraryWithSource(src, nil)` as in the reference, so there is no
  extra `CompileOptions` acquisition and the seven counted acquisitions are source string,
  library, vertex function, fragment function, descriptor, straight pipeline, premultiplied
  pipeline. A successful `painter_create` therefore reports acquired 7 / released 5; any
  failure reports acquired == released.
* **Failure injection.** `painter_create_impl` and `upload_impl` take an optional `^Hook`
  (nil in production). `hook_try` forces the selected acquisition to nil before it happens;
  there are no mutable globals.
* **Autorelease.** `painter_create`, `painter_destroy` and `upload_rgba8` open their own
  `NS.scoped_autoreleasepool()` only after cheap argument rejection. `validate_draws` and
  `emit_draws` create no autoreleased objects. The `+0` texture descriptor is never released.
* **Duplicate pipelines.** `painter_destroy` releases a pipeline handle that appears twice
  only once (corrupted value), then clears the owner.
* **No Quint model.** The package owns no tickets, counters or lifetime transitions; creation
  and destruction release native handles directly and the host owns submission. The design
  makes a Quint model, Rust backend and ITF replay conditional on introducing stateful
  lifetime transitions, so none were added. The consumer's `Owner` struct is a harness
  simulation of the host contract, not package state.
* **Dependencies.** The consumer is the only importer. Production code imports only
  `../metal`, `core:*`, `base:*` and `vendor:darwin/Metal`.

## Lean obligations (`Decisions.lean`)

Proved over exact integers: the ordered upload guards and the equivalence of the quotient
decision with `(height-1)*stride + row <= length` (`upload_ok_imp`, `upload_ok_of`,
`quotient_iff`); rows lie inside the slice and do not overlap; height one needs exactly one row;
the 3x1 stride-64 12-byte case is accepted although `stride*height` exceeds it; accepted layouts
stay below 2^30 bytes; zero and negative clip extents and the precedence of invalid metadata
and failed sampling conversion (`geo_ok_iff`, `negative_clip_rejects`, `zero_clip_none`,
`zero_clip_precedence`); for every pixel `E(e) <= p <-> 2eN <= (2p+1)L` (`edge_iff`), clamping,
monotonicity, center membership, adjacent partition and disjointness, empty iff uncovered,
positive in-range scissor on hits, the dyadic scaling identity and independence of the sampling
box and UV numerator and divisor from the clip.

`main` prints `IN` rows and `OUT` rows from those same definitions. Kinds: `U` upload layout,
`P` pipeline identity, `D` encoder and target device guard, `T` native dimension extremes
(including `2^64-1`), `G` dyadic geometry and flagged metadata. The Odin driver
(`vectors_test.odin`) feeds every `IN` row to `upload_layout`, `identity_guard`, `device_guard`,
`dims_ok` or `plan_draw` and writes the `OUT` rows; `check.py` requires an identical, nonempty,
unique-keyed sequence at both optimization levels.

Not proved: IEEE rounding, Metal precision, shader output, compiler output, object lifetime and
the driver. The step from the Odin `ceil` rule to the integer test is stated in the file header.
