# Styled text implementation

macOS AppKit and Metal, Odin dev-2026-12, package `gekko_text`. Implements
`design.md` in this directory.

## Files

| File | Change |
| --- | --- |
| `text/styled.odin` | New. `Color_Run`, `rasterize_styled`, validation, plan, glyph-run painter, style mapping. |
| `text/raster.odin` | Private `raster_geometry` factored out of `rasterize`; its measurement, limits and padding are moved verbatim. No public signature changed. |
| `text/Styled.lean` | New. Range projection proofs. |
| `text/styled_test.odin` | New. Tests below. |

No changes to shaders, painter, upload, `mise.toml`, dependencies or other packages.

## Behaviour

- `rasterize_styled(bm, line, rgba, runs, scale, allocator)`. Empty or nil `runs`
  delegates to `rasterize` unchanged.
- Validation (all `.Bad_Input` unless noted): nil `bm`/`line`; `.Not_Ready` for an
  unready or destroyed line; default and run colors finite in [0,1]; scale finite in
  (0,64]; more runs than scalars; every run `0 <= from < to <= len(text)`, `from >=
  previous.to` (compared before any arithmetic), both ends exact scalar starts of the
  UTF-8 prefix table. The whole list is checked before any shortcut.
- Effective partition (default gaps plus runs projected up to the next safe stop,
  empty projections dropped) is summarized without allocation. One effective color
  uses `rasterize` with that color; no visible segment gives `rasterize` with zero
  alpha (empty bitmap, scale and allocator kept). Geometry is never cropped to
  visible colors.
- Otherwise one bitmap with the shared `raster_geometry`, one DeviceRGB premultiplied
  BGRA context, same transform as `rasterize`. Each `CTRun` of the original `CTLine`
  is drawn with `CT.RunDraw` over maximal glyph subranges of equal effective color,
  with text matrix and pen reset per call (run positions are line relative). Glyph
  color: string index -> exact scalar start -> last safe stop at or before it ->
  last run starting at or before the stop and ending after it, else the default.
  An index outside the line, negative, a low surrogate or the end sentinel returns
  `.Inconsistent_Ranges`.
- Opaque foreground color so color glyphs keep native colors. All visible effective
  alphas equal: draw opaque and apply `rasterize`'s rounded multiplier once. Otherwise
  per span `ContextSetAlpha`, no final multiplier. Zero-alpha spans draw nothing.
- Scratch: only a single index buffer sized to the largest native run (count prepass),
  and only when `CTRunGetStringIndicesPtr` returns nil. Freed on every exit; the bitmap
  is destroyed on any error after allocation.
- Production adds no readback, draw call or global state. `Styled_Probe` (private,
  nil in production) lets tests count glyphs, lookup steps, spans, draw calls, scratch
  bytes and bitmaps, and force the index-copy path.

## Proofs (`text/Styled.lean`)

Over strictly increasing stops containing 0 and `L`: `ceilStop` is a stop, least,
monotone, fixes stops, idempotent, stays within `L` (`ceil_mem`, `ceil_least`,
`ceil_mono`, `ceil_fix`, `ceil_idem`, `ceil_le_length`); `ceil_key`:
`ceilStop a <= s < ceilStop b <-> a <= s < b` for stops `s`. Lifted to run lists:
`project_lookup` (projection never changes the owner of a stop, including dropped
empty intervals), `project_within`, `project_disj` (order and disjointness preserved),
`lookup_of_match`, `projected_owner` (unique owner) and `lookup_end` (the default owns
offset `L`). The Odin binary search is checked against a linear oracle in tests, not in
Lean. Native glyph indices, coverage and Metal are not certified.

## Tests (`text/styled_test.odin`)

Compatibility with `rasterize` (nil, empty, uniform, identical adjacent, transparent,
spaces, NUL, empty text, three scales); exact alpha masks and per-zone byte equality
against uniform references; transparent default and override; common and varying
opacity; shaping snapshot (metrics, stops, hit tests) plus mask comparison for Japanese,
decomposed accents, flags, skin tone, ZWJ, Hebrew/Latin, Arabic and ligature-prone
text; a split inside one native run; cluster ownership and mark-only ranges; RTL visual
order; native emoji colors and scaled alpha; exhaustive and randomized mapping against a
linear oracle plus impossible native indices; adversarial input table; oversized
geometry; every-allocation-failure unwinding with live-byte tracking (pointer and forced
copy paths); a 1500-run fragmented line with bounded counters; real offscreen Metal at
1x, 2x and 1.25x by 1.5x (one sprite, translucent overlap on an opaque background, clip
through ink) against `cpu_model`, with known colors checked.

## Not covered

Round 2 (test-only, see `tests.md`) added coverage for `encode_composite` with styled
sprites against the two-pass path, an observed native `fi`/`fl` ligature with a color
boundary inside it, a color split inside one RTL run, validation before every shortcut,
and a fragmented line with combining marks. Production code and proofs are unchanged.

- Round-2 tests are not yet compiled or run by the worker (shell refused `odin`).
- Exact-equality zone checks assume `CTRunDraw` of a glyph subrange matches `CTLineDraw`
  placement, as the design requires; this is what those tests verify on device.

## Verification status

e84ece1 (production and proofs): `mise run test` passed on the coordinator, 83 text tests
and 53 Lean theorems; the review also ran `odin test text -vet -out:.raven/styled-tests`
(83/83, exit 0) and `.raven/raven lean prove text/Styled.lean` (exit 0, 53 theorems).

Round 2 test additions: not run by the worker (`odin` required approval). Coordinator
must run `odin test text -vet -out:.raven/styled-tests` from the checkout root in the
foreground and record the exit status and log; 88 text tests are expected. The Lean proof
is untouched.
