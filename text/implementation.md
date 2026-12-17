# CoreText and Metal text implementation

See the [design](design.md) and [test results](tests.md).

## Files

| File | Contents |
| --- | --- |
| `index.odin` | `Error`, strict UTF-8 validation, hard-break rejection, `Index_Table` prefix pairs, total binary-search conversions, caret-stop glue rules (`glue_allowed`, `caret_stop_units`). Pure CPU, no Apple imports. |
| `line.odin` | `Line`, `line_init` and `line_destroy`, `Metrics`, `Stop`, `Caret`, `Affinity`, `caret_at`, `hit_test`, `byte_to_utf16` and `utf16_to_byte`, placement helpers (`baseline_y`, `centered_pen_x`, `label_height`, `scale_for_target`). Uses CT, CF and CG. |
| `raster.odin` | `Bitmap`, `rasterize` and `bitmap_destroy`: scratch-context ink measurement unioned with the typographic box, one device pixel of padding, grayscale antialiasing, one `CT.LineDraw`, opacity applied once to all four premultiplied channels. |
| `painter.odin`, `sprite.metal` | `Painter`, `Sprite`, `Draw`, `painter_init`, `upload`, `plan_draw`, `encode`, `painter_destroy`, `sprite_destroy`. The embedded shader reads the texel at floor(fragment position) minus the sprite origin. The blend is Add with One and OneMinusSourceAlpha for RGB and alpha. |
| `Index.lean` | Index conversion proofs over `Nat`. |
| `index_test.odin` | CPU tests: tables against a linear scan at every offset from -2 to two past the end (plus `max(int)` and `min(int)`), the known `a😀b` and `𠮷野 Lean` values, malformed UTF-8 and every hard break, glue rules for combining marks, flags, skin tones, ZWJ families, keycaps and surrogates, and fail-closed native ranges. |
| `layout_test.odin` | Core Text tests: metrics and size scaling, trailing spaces, empty text, family substitution, input validation, safe stops over CJK, emoji, combining, ligature, RTL and mixed bidi text, hit-test sweeps checked against direct Core Text queries, raster premultiplication, padding, baseline orientation with `T` versus `g`, color emoji, zero opacity, tracking-allocator leak checks and a failing-allocator sweep. |
| `contract_test.odin` | Contract, boundary and differential tests (CPU and Core Text). |
| `gpu_test.odin` | Offscreen GPU readback (see below). |
| `review_test.odin` | Regression tests for the corrective pass (findings 1 to 3). |

## Public API (units: f64 logical points, top-left origin, y down; offsets are signed `int`)

- `line_init(&line, utf8, family, size_pt, allocator) -> Error`, `line_destroy(&line)`
- `line_metrics`, `line_stops`, `byte_to_utf16`, `utf16_to_byte`
- `caret_at(&line, byte, affinity)`, `hit_test(&line, x)`. x is relative to the pen origin; the caller subtracts the pen x before testing and adds it back to draw a caret.
- `rasterize(&bitmap, &line, rgba, scale, allocator) -> Error`, `bitmap_destroy`. rgba is straight and normalized; scale is device pixels per point.
- `painter_init(&painter, &renderer)`, `upload(&sprite, &painter, &bitmap)`, `encode(&painter, cmd, target, logical_size, draws)`, `sprite_destroy`, `painter_destroy`
- Emaki and Bukko helpers: `baseline_y(metrics, top, height)`, `centered_pen_x(metrics, center_x)`, `label_height(size)` (1.25 × size), `scale_for_target(lw, lh, pw, ph)`.

Compose backgrounds with `metal.encode_quads`, which clears. Then call `text.encode` on the same command buffer and target; it uses a Load/Store pass and never clears. The caller commits.

### Ownership

- `Line` owns its font, CTLine, CFString, cloned text, resolved family, index table and stops, all through the allocator saved at init. It must stay at a stable address and must never be shallow-copied.
- `Bitmap` owns its bytes independently of the line.
- `Sprite` owns only its texture and copies the placement metadata.
- `Painter` borrows a ready `metal.Renderer` and owns only its pipeline.
- Inputs (text, family) are borrowed only during construction.
- Every `*_destroy` resets its record and is safe on a zero or already destroyed record.
- Failed `line_init`, `rasterize` and `upload` unwind everything they allocated and leave a zero record.
- `painter_init` makes no heap allocations. Its native error text lives in an inline 256-byte buffer, read with `painter_detail(&painter)` (this replaces the former `detail` string field). A failed `painter_init` leaves a zero record apart from that text, so `painter_destroy` after it is optional but harmless.
- Every public pointer entry point rejects nil: constructors return `.Bad_Input` (`.Not_Ready` for a nil painter in `upload` and `encode`), queries return `.Bad_Input` or zero values, and destroyers do nothing.
- `rasterize` requires `scale` in (0, 64] on both axes. `upload` first runs `bitmap_validate`: width and height in 0...16384, `stride >= 4*width`, `height <= len(pixels)/stride` (no overflow), a finite positive `scale`, and offsets within ±2^30. Nothing is written to the sprite or the driver until this passes. A zero `Bitmap` (no scale) is rejected; an empty one from `rasterize` carries its scale and uploads as a texture-less sprite.
- `encode` opens an autorelease pool before any Objective-C call and checks that `cmd`, `target` and the painter share one device.
- The caller must drain outstanding GPU submissions before `painter_destroy` and `renderer_destroy`, and keep sprites alive through encoding.

## Corrective pass results (review findings 1 to 5)

- Finding 1: `hit_test` now takes the Core Text hint only through `safe_hint`, which requires an exact stop match.
- Finding 2: `upload` validates with `bitmap_validate` before touching the sprite or driver, nil-checks the texture descriptor and staging contents, bounds the staging size, and unwinds to a zero sprite on every failure.
- Finding 3: nil guards on all public entry points, scoped autorelease pools in `painter_init`, `painter_destroy`, `sprite_destroy`, `upload` and `encode`, nil checks for the library source, pipeline descriptor and render pass descriptor, a `cmd->device()` check, and heap-free painter failure ownership (inline detail text).
- Finding 4: the attributed string length is checked before any attribute range is set, and `cf_to_string` returns `.Native` or `.Allocation` precisely.
- Finding 5: `gpu_init` frees the `renderer_init` error, the hard-break test now covers "ab" + break + "ab", `contract_test.odin` has `#+build darwin`, the scratch raster context matches the drawing context's smoothing and text matrix, design.md uses `-no-entry-point`, and `review_test.odin` adds the missing negative lifecycle tests.

The macOS run with `-vet` passed 55 tests, including the minimum signed
integer bearing. Bound comparisons avoid overflowing signed absolute values.

## Deviations and decisions to review

- Positions inside a composed sequence are floored to the previous safe stop, as designed. The glue rules are a conservative extra filter: a stop must be a CF composed-character boundary and must pass `glue_allowed`.
- Upload uses a shared texture with `replaceRegion` when `hasUnifiedMemory()`, otherwise a private texture filled by a staging buffer (256-byte pitch) and a blit that is waited on. The private path has never been run on a non-unified GPU.
- Hit-test tie-breaking and the epsilon (1e-9 relative) are an interpretation of the design text.
- `Sprite_Constants` and the MSL `SpriteConstants` are 32 bytes with `rect` at 0, `origin` at 16 and `size` at 24. The Odin side has compile-time `#assert`s.
- The Lean model uses `pre` and `rank` defined by structural recursion instead of arrays and binary search. The Odin binary search is connected to it only by the CPU tests. The model proves the design obligations: strict growth, rank bounds, uniqueness, monotonicity, zero, saturation, `F(B i) = U i`, `G(U i) = B i`, `G(F b) = B(rB b)`, `F(G u) = U(rU u)`, idempotence, and the `a😀b` and `𠮷野 Lean` examples. It says nothing about CF segmentation, fonts or the GPU.

The rasterizers translate by `phase_x` in device pixels before scaling and
include it in the horizontal floor/ceiling bounds. CoreGraphics subpixel
positioning is enabled and font subpixel quantization disabled. The default
phase is zero and the accepted interval is closed [-0.5, 0.5].
