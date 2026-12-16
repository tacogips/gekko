# Inline emphasis verification

## Independent checks on 2026-12-16

The 113-test snapshot before the negative-bearing and shaping additions
passed all 31 verification commands, including debug, speed and bare runs.
The current candidate requires its own full run and Neon review.

### Added native checks

* Debug and speed builds passed the three shaping tests. Each snapshot
  records glyph IDs, run identity by index, font pointers, native positions,
  UTF-16 indices, byte prefixes, stops, carets and hit tests. A confirmed
  single-glyph ligature survives a style change inside the pair. A Hebrew
  run after a Latin prefix has descending logical indices and reverses
  the positions of the colored stems when the colors swap.
* Metal validation passed in both builds with bold alone and combined with
  shear. The bold-only sample must gain coverage without tilting.
* Both builds passed full BGRA comparisons against two independently drawn
  Core Text masks. Each side must contain solid overlap and single-strike
  fringe pixels for upright and oblique text at three scales. The permitted
  channel error is two levels on the 0–255 scale.
* Both builds passed edge fixtures covering a left descender, first and last stems, a clear
  override crossed by adjacent oblique bold ink and translucent emoji.

### Model and replay coverage

* Raven audited 83 theorems across 147 declarations in `Emphasis.lean` after
  the additional projection, stop scanning, tiling, strike and allocation proofs. Lean 4.36.0
  accepted the file with warnings treated as errors. The audit reported only
  propext, Classical.choice and Quot.sound.
* Quint 0.35.0 with the Rust evaluator and seed 12345 produced 12 named
  histories and 100 sampled histories of 32 transitions each. The observations
  include initialization. The independent partition uses the next input key
  to find block ends and retains committed spans across aborted runs.
* At the previous baseline, both debug and speed builds passed 109 native tests each. Each compared
  2,052 Lean rows and 3,369 replay observations. Changing an observed box
  width and a cursor in actual output triggered both comparators. These runs
  used the same model and vector definitions before the additional Lean proofs
  and automated model mutations.
* Debug and speed comparisons passed for 3,317 Lean rows and 3,369 replay
  observations. The extension covers 1,176 range combinations, nine UTF-16
  offsets and 80 union cases. Five separate corruptions were rejected at
  their intended fields (width, dispatch mode, range, offset and union).
* All three focused Metal tests passed in debug and speed builds. These
  include clipping and translucent overhangs after bitmap release.
* In the separate model controls a wrong pending key violated `group_ok`
  on push. Omitting a pixel release violated `life_ok` on destroy with a
  previously owned bitmap. The gate checks both exit status and final ITF state.

| Operation | Transitions |
| --- | ---: |
| begin_run | 867 |
| push | 278 |
| finish | 280 |
| abort | 265 |
| rasterize | 731 |
| destroy | 836 |

| Fault site | Observed failures |
| --- | ---: |
| Space | 115 |
| Measure | 112 |
| Pixels | 96 |
| Draw context | 94 |
| Scratch | 55 |
| Late mapping | 110 |

Fault counts use the actual failure events. A scratch request without index
copying does not count as a scratch failure.

## Reproduction and limits

Run `mise run verify:text-emphasis` from the repository root. Inspect the
fresh manifest, compiler logs and ITF witnesses in the reported directory
under `.raven`. Only a complete successful run establishes a gate pass.
Run `mise run test` for integration. The checks above are component results.

The proof assumes valid line tables and uses exact coordinates. Pixel output,
Core Text shaping and floating-point rounding require native checks.
The plan_agrees theorem compares visible flags with a nonterminal stop scan.
