# Inline emphasis verification

## Independent checks on 2026-12-16

* Raven audited 62 theorems across 125 declarations in `Emphasis.lean` after
  the additional projection, tiling, strike and allocation proofs. Lean 4.36.0
  accepted the file with warnings treated as errors. The audit reported only
  propext, Classical.choice and Quot.sound.
* Quint 0.35.0 with the Rust evaluator and seed 12345 produced 12 named
  histories and 100 sampled histories of 32 transitions each. The observations
  include initialization. The independent partition uses the next input key
  to find block ends and retains committed spans across aborted runs.
* Both debug and speed builds passed 109 native tests each. Each compared
  2,052 Lean rows and 3,369 replay observations. Changing an observed box
  width and a cursor in actual output triggered both comparators. These runs
  used the same model and vector definitions before the additional Lean proofs
  and automated model mutations.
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
Core Text shaping and floating-point rounding require native checks. The
remaining review includes the broader Metal clip and lifetime matrix,
shaping and alpha fixtures, additional oracle inputs and equivalence of
visible segment flags to scanning all nonterminal stops.
