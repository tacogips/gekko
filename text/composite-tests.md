# Fused composite pass verification

On Apple M4, all 19 Metal tests and 59 text tests passed, including the four
device tests below. Use `mise run test:metal` and `mise run test:text` to
reproduce the tests and Raven Lean checks. The executable benchmark uses
`mise run bench:composite`. See [measurements](composite-implementation.md#measurements).

The Lean model treats the quad and sprite operations as ordered functions on
pixels. It assumes the renderer supplies the modeled visible records and
integer boxes. Device tests separately check shader blending, rounding and
actual attachment data.

## Tests in `text/composite_test.odin`

- `composite_matches_two_pass`: byte-exact BGRA readback of the old two-pass
  path against `encode_composite`. Runs at 1x and 2x. Quad counts are 0, 1, 127,
  128 and 255, with skipped and overlapping translucent quads. Both clear
  colors, clipped and negative-origin sprites, and empty or fully clipped draws
  are included. Order reversal and zero pixels outside a clip are also checked.
- `composite_known_pixels_and_cpu_model`: independent pixel values and the CPU
  source-over model.
- `composite_makes_no_odin_allocations`: zero allocator calls while encoding.
- `composite_rejects_without_touching_target`: about 20 invalid inputs. Each one
  must give the exact error and leave the descriptor unchanged. A blit appended
  to the same command buffer must read back the exact sentinel image.

The invalid descriptor cases include width and height overrides, array
length, level, slice, depth plane, resolve targets, extra color attachments
and a 4× MSAA texture. A second physical GPU, a non-null rasterization rate
map and a forced nil encoder remain untested.
