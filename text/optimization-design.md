# Metal sprite encoding at 1aec62e

Optimize CPU time per visible sprite in `encode_composite`. Measure each change independently, then retest the retained combination. Keep public APIs and Lean contracts unchanged.

## Candidate changes

1. **Reuse placement.** During existing preflight, append the first 64 visible pairs of sprite pointer and exact `Placement` to a fixed local array. Track the input index immediately after the last saved draw. Continue checking every input and counting visibility after capacity. Emit saved entries in order, then, only on overflow, rerun `plan_draw` on the remaining suffix and skip invisible draws. Share one draw emitter. For 60 visible draws this cuts 120 plans to 60 even with distinct textures. Read only initialized entries. Keep scratch local to the call, with no heap allocation, global cache or GPU wait.
2. **Upload constants once.** Keep the 32-byte vertex layout and full sprite strip. Copy signed origin and size into two flat integer vertex outputs on all four corners. Remove the fragment buffer argument and `setFragmentBytes` together. Retain the exact floor, signed subtraction, bounds discard and integer texture read. This removes 60 calls and 1,920 bytes of redundant payload at 60 visible draws. Extra varying traffic may cost GPU time.
3. **Bind by visible run.** Start with unknown texture state after quads. Always bind the first visible texture, then bind slot zero only on pointer change across both emission paths. Invisible draws change no state. Keep every scissor, vertex upload and draw. Expect 60 binds for 60 unique textures and one for a single run. Drop this branch if repeated runs show no benefit.

## Proof and test obligations

- Preserve first-error order, device, scale, alias, metadata and numeric checks even for clipped, empty and overflow entries. Keep standalone validation narrower. Reject a bad final draw after 65 visible draws with descriptor, command buffer and sentinel pixels untouched. Preserve nil-encoder rollback, composite Clear/Store even with no sprites, and standalone Load/Store or no pass.
- Under stable inputs the saved prefix is exactly the visible subsequence through its last saved index. Replanning the disjoint suffix completes the same trace once. Check 0, 1, 63, 64, 65 and 257 visible draws with interleaved skips and texture runs crossing capacity. Preserve quads first and premultiplied sprite order (`composite_trace`, `fused_eq_two_pass`).
- Identical flat values on both triangles must yield the original texel at every covered pixel. Preserve baseline snapping, half-open scissor intersection and blend factors (`scissor_has`, `texel_in_bounds`, `clip_outside_untouched`). Lean does not verify the shader ABI. Compare every BGRA byte against baseline readbacks with identical inputs, plus known pixels and split-pass tests. Include negative origins, half-pixel ties, fractional and one-pixel clips, transparent overlap and reversed order at 1× and 2×. Run allocation checks on both sides of capacity.

## Acceptance experiment

Build unchanged 1aec62e production sources and each candidate with Odin dev-2026-12 `-o:speed` using identical offscreen harness code. Save binaries and full logs under `.raven`. On the same Apple silicon Mac record device, OS and compiler. Compare fused against baseline fused. Split shares the emitter and serves only as a control.

Extend the three-texture harness with 60 separately uploaded line/label textures, all visible and verified before timing. Primary case uses 800×600 points, 2× and 8 quads. Repeat with 255 quads and at 1×. Include zero draws, one repeated texture, alternating textures, mostly clipped draws and 65/257 visible overflow. Hold geometry and coverage fixed across builds.

Alternate build order over four paired runs per case, each with 30 warmups and 181 measured samples per build. Report per-build median and nearest-rank p95 separately for CPU encode (µs, excluding setup, commit and wait) and GPU command duration (ms, end minus start). Estimate marginal CPU cost as (60-draw median − zero-draw median) / 60. Reject incomplete runs or missing timestamps.

Proposed gate: require ≥5% lower marginal CPU cost in at least three of four primary pairs and no repeatable >5% regression in CPU p95 or GPU median/p95 across controls or primary. Recheck noisy results. Claim GPU improvement only with reproducibly lower GPU timings. Require all correctness checks before acceptance.

## Baseline verification

Complete logs use the prefix `.raven/opt17-design-`. Each includes the command and final exit status.

| Check | Exit | Log suffix |
|---|---:|---|
| `odin test text -vet -out:.raven/opt-text` | 1 | text.log |
| `.raven/raven lean prove text/Composite.lean` | 0 | lean.log |
| `mise run test` | 1 | suite.log |
| `odin build text/bench -o:speed -out:.raven/opt17-design-base` | 0 | build.log |
| Baseline 2×, 8 quads, 60 draws | 1 | base.log |

Metal checks and benchmark stopped at `renderer_init: stage device: no Metal device available`. The suite stopped in `test:metal`. No timings or optimization claims are available. Hardware acceptance remains with the coordinator.
