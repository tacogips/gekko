# Picking design review

Approved for implementation.

The revised design settles every ordering and hit decision using bounded exact arithmetic on the supplied binary64 coordinates. Positive denominators make the cross products preserve score order and equality. Strict replacement preserves the earliest original pair, including duplicate vertices and ties with different denominators. The 12,800-bit capacity covers the largest score comparison, which is strictly below 2^12,597. The scan validates every vertex and checks score representability for the winner. The proposed public rounding keeps exact endpoint classification, point reconstruction, score ordering and radius tests consistent when returned parameters or scores round to endpoints or zero.

The Lean clamp theorem establishes the minimum of the variable squared term, and the ordered update theorem supplies the prefix induction step for stable ties. Correct the scaling sentence in the proof explanation when carrying the design into implementation. For `r(u) = w - (u/d)e`, the identity is `d² |r(u)|² = d² |w|² - d n² + d (u-n)²`. Equivalently, `d |r(u)|² = d |w|² - n² + (u-n)²/d`. The positive factor on `(u-n)²` gives the reduction the existing theorem needs. The Quint invariant independently checks prefix validity and the index choice in the bounded model.

The package boundary agrees with the current sources. The query can reuse `paths.Point` and `finite`. The geometry and strip helpers have different numerical or geometric contracts. The external consumer can exercise both exports without a graphics device, and the screen transform and selection rules stay with the caller. The exhaustive small-grid oracle obtains its minimum by enumerating interpolation parameters and comparing squared residuals, and the extreme fixtures cover original-coordinate cancellation, rounded score ties, overflow, and subnormal results. The transformed connector, allocator checks and twin Odin modes are feasible through the proposed `verify:picking` task.

## Verification evidence reviewed

| Check | Exit | Complete log |
| --- | --- | --- |
| Pinned Raven Lean proof and axiom audit | 0 | `.raven/picking-revision-lean.KhwAc9jW` |
| Raven Quint typecheck and bounded simulation | 0 | `.raven/picking-revision-quint.4ZaTkq1d` |
| Independent rational fixture probe, 18 variants | 0 | `.raven/picking-revision-fixtures.CsCKc9Cc` |
| Raven build and baseline `paths` dependency closure | 0 | `.raven/picking-design.cG63Lh8g` |

The Quint trace directory `.raven/traces.0518568160` contains the logged 20 traces. In this review checkout `.raven` resolves to the checkout-local directory containing the pinned CLI and evidence. The recorded paths match the files. The review read the saved evidence without rerunning checks that write to Raven. Final review must verify the production exports against the independent oracle, confirm zero allocations, and inspect the complete debug and speed verification logs after implementation.
