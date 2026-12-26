# Styled text tests: results and limitations

Scope: `text/styled.odin`, `text/styled_test.odin`, `text/Styled.lean` and this
directory. Package `gekko_text`, macOS Metal, Odin dev-2026-12. Acceptance
cases are those of `design.md`. Production code and proofs at e84ece1 are
approved; round 2 changed only `text/styled_test.odin` and these handoffs.

## Verification status

Baseline (coordinator, e84ece1, before round 2): `mise run test` passed, 83 text
tests and 53 Lean theorems. The review of e84ece1 ran both focused commands with
exit 0 (logs `.raven/styled-review-tests.log`, `.raven/styled-review-lean.log`).

**Round 2 additions have not been compiled or run.** The round-2 worker shell
refused `odin` (`odin version` and `odin test text -vet -out:.raven/styled-tests`
both returned "requires approval") and heredoc/compound commands. The new test
code was written against the helpers by reading only. The coordinator must run,
from the checkout root, in the foreground, and record the final exit status and log:

| Command | Status after round 2 |
| --- | --- |
| `odin test text -vet -out:.raven/styled-tests > .raven/styled-tests.log 2>&1; echo $?` | **Not run by this worker**; expected 88 text tests (83 + 5 new) |
| `.raven/raven lean prove text/Styled.lean` | Unchanged and not re-run; last known exit 0, 53 theorems |

Expect that the first real run could show a compile or `-vet` finding in the
new code, or a font-dependent failure in the ligature test (see limitations).

## Round 2: review gaps closed

Review findings (`review.md`) and the tests that close them. All are in
`text/styled_test.odin`; existing checks were kept, two were tightened.

| Review item | Closing test or edit |
| --- | --- |
| 1 Medium: `encode_composite` with a styled sprite | `styled_encode_composite_matches_two_pass_and_model` renders styled sprites through the real fused `encode_composite` and through the standalone `encode_quads` plus `encode` path on private targets, then reads both back. Five cases at 1x, 2x and 1.25x by 1.5x: transparent clear with two sprites, opaque clear with translucent overlap, clip through ink, and quads under sprites with transparent and opaque clears. Fused versus two-pass must be byte-identical over the whole image (so untouched pixels are covered); the three quad-free cases must also match `cpu_model` within 2; known red, blue and green appear. |
| 2 Medium: observed native ligature with a split inside it | `styled_split_inside_confirmed_ligature` probes `Hoefler Text`, `Palatino`, `Baskerville`, `Didot`, `Times New Roman`, `Georgia`, `Zapfino`, `Apple Chancery` and the default font for `fi` or `fl`, and accepts a candidate only if Core Text reports fewer native glyphs than scalars (`CT.RunGetGlyphCount` summed over `CT.LineGetGlyphRuns`). It fails if none ligates. With a boundary at byte 1 (inside the ligature) the raster must equal the uniform first-cluster color byte for byte, with zero pixels of the second color; with only the first scalar overridden the raster equals the uniform override. Line metrics, stops and hit tests are unchanged. Runs at all three scales. |
| 3 Medium: color split inside one RTL run | `styled_rtl_split_inside_one_run_follows_visual_order` colors the logically first Hebrew letter red and the last green (rest of text blue) and requires the minimum red x to exceed the maximum green x; the swapped assignment must flip that order. Both colors must be present, premultiplied, same geometry, at three scales. |
| 4 Low: tolerance and edge cases | Tightened `styled_oversized_geometry_is_too_large` and `styled_every_allocation_failure_unwinds` from `zero or pixels == nil` to the full zero output record. Added `styled_validation_precedes_every_shortcut` (invalid or NaN runs with a transparent default, NaN on a collapsed mark-only range, continuation-byte starts, out of range, overlap, reversed). Added `styled_fragmented_marks_line_has_bounded_work` (400 repeats of `a e U+0301 b`, 1200 runs with adjacent repeated colors, counters and pointer versus copy agreement). The opacity test's 2-channel tolerance was **not** tightened to 1, because that could not be validated without running; see limitations. The GPU color-zone point is covered by the fused-versus-two-pass maximum channel delta being reported and required to be 0, plus the existing model comparison. |
| 5 Low: stale handoffs | This file and `implementation.md` now state the real status. |

## Earlier tests (kept)

Compatibility with `rasterize` (nil, empty, uniform, identical adjacent,
transparent, spaces, NUL, empty text, three scales); exact alpha masks and
per-zone byte equality against uniform references; transparent default and
override; common and varying opacity; shaping snapshot plus mask comparison for
Japanese, decomposed accents, flags, skin tone, ZWJ, Hebrew/Latin, Arabic and
ligature-prone text; a split inside one native run; cluster ownership and
mark-only ranges; RTL visual order across runs; native emoji colors and scaled
alpha; exhaustive and randomized mapping against a linear oracle; adversarial
input table; oversized geometry; every-allocation-failure unwinding with
live-byte tracking (pointer and forced copy paths); a 1500-run fragmented line;
real offscreen Metal at three scales through `encode`; the differential,
boundary and delegated-path allocation tests of stage one.

## Known limitations

- **Round-2 tests were not executed by this worker.** They are unverified until
  the coordinator runs the focused command above.
- The ligature test depends on installed system fonts. If none of the listed
  families ligates `fi` or `fl` it fails with an explicit message rather than
  skipping, which is the intent. It assumes a ligature glyph reports the string
  index of its first scalar, so the whole glyph takes the first scalar's color;
  if Core Text reported a different index the exact-equality assertion would
  reveal it, which would then be a design question, not a test typo.
- Exact equality between the multicolor path and `rasterize` for a single
  isolated glyph relies on the same assumption as the earlier zone tests.
- The RTL test classifies "pure" red and green pixels with alpha at least 200 and
  a 90 percent channel share; very thin glyph strokes at 1x could leave too few
  such pixels. It reports the counts if so.
- The opacity test keeps its 2-channel tolerance; tightening to 1 is left to a
  run that can check it.
- The transparent delegated case allocates nothing, so its failure loop does not
  iterate. It still checks success and zero live bytes.
- The differential test assumes ink of a glyph stays inside its zone (three
  spaces of padding at 28 pt).
- The shaping mask test allows a small share of antialiased edge pixels to
  differ because separate `CTRunDraw` spans are not guaranteed bit-identical to
  one `CTLineDraw` where glyph edges overlap.
- No defect in production code or the Lean proof was observed in round 2. None
  recorded for coordinator triage; if a round-2 test fails on the first run,
  triage whether it is a test assumption or a production defect before changing
  `styled.odin`.
