# Batching test record

Design: `batching.md`. Implementation: `renderer.odin` (`encode_quads_stats`,
`flush_quad_batch`, `QUAD_BATCH_CAPACITY`, `Encode_Stats`), `shaders.metal`
(`records[instance_id]`), `Batch.lean`, `batch_test.odin`.

## Verification on macOS

`odin check metal -vet -no-entry-point` passed. The Metal suite passed
19 tests, including offscreen readback, and the Raven audit for
`metal/Batch.lean` passed with 34 theorems. Run `mise run test:metal`.

## What the tests assert

`batch_counts_and_pixels` (`batch_test.odin`) for visible counts
0, 1, 2, 126, 127, 128, 253, 254, 255, 381, 382, 398 at 40x20 (1x), and for
128, 255, 398 at 60x30 (1.5x) and 53x27 (fractional, odd):

- `Encode_Stats` equals `{draws = ceil(n/127), visible = n, bytes = 32n}` for the
  clean scene and for the same scene with rejected quads (NaN, alpha 0, disjoint
  clip, no-center sliver) inserted before and after the visible quads at batch
  positions 0, 125 and 126, plus both ends.
- Every device pixel is within 2 code values of the unbatched CPU reference.
- The scene with misses reads back identical to the clean scene.
- Fillers are opaque on distinct cells (stale tail or dropped record is visible).
  Visible fills 127/128 (one-based) overlap in cell 0 as half red then half
  blue over transparent black: expected RGBA (64, 0, 128, 191). Fills 254/255
  overlap in cell 1 as half green then half blue: expected (0, 64, 128, 191).
  Both pairs straddle a batch boundary. At n = 127 cell 0 must hold half red alone.

`batch_stats_contract`:

- Counters are zeroed before validation (a failing call leaves them all zero).
- `encode_quads` (no counters) and a nil stats pointer still work.
- Empty and fully skipped input yield zero draws and zero bytes, and still store the clear color.

`Batch.lean` proves, over `Option` records: the ordered flattening equals the
visible list with duplicates, every submitted batch has 1..127 records, each
payload is below 4096 bytes, and the draw count is `(V + 126) / 127`.

## Measured command submission

Run `mise run bench:quads` in a Git checkout containing the baseline
commit 7471c79. The script builds both Odin implementations with
`-o:speed`, renaming the older package for linking. Mode 0 submits
one draw for each visible rectangle. Mode 1 uses instancing and counts
actual draws on an extra untimed frame.

The test alternates submission order to a shared 1600 × 1200 BGRA8 target
and queue, waits for command completion, and compares every output byte
outside the timed region. Each pipeline has ten warmups and 61 samples per
case. CPU time covers encoding only. GPU time comes from the command buffer.
The fixture uses overlapping 24 × 12 translucent rectangles.

One local run on macOS with Odin dev-2026-12 produced these medians in µs.

| Visible | Draws before → after | CPU before → after | GPU before → after |
| ---: | ---: | ---: | ---: |
| 1 | 1 → 1 | 5.1 → 5.3 | 158 → 158 |
| 127 | 127 → 1 | 13.9 → 7.6 | 169.8 → 163.3 |
| 128 | 128 → 2 | 16.7 → 9.0 | 170.8 → 164.3 |
| 1,024 | 1,024 → 9 | 70.8 → 27.3 | 255.0 → 189.7 |
| 4,096 | 4,096 → 33 | 276.7 → 92.3 | 546.3 → 300.2 |
| 16,384 | 16,384 → 130 | 1,775.0 → 572.9 | 1,971.1 → 964.0 |

All nine sizes including 0, 32 and 126 matched byte for byte. Absolute
times varied substantially across separate processes. The measurement
excludes app layout, input, text and presentation. Both implementations
are Odin. A comparison with Rust requires a matched Rust workload.
