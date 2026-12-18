# Measuring Copy Acquisition Stalls — Design Review

## Verdict

**APPROVED (`approved: true`)**

Independently reviewed [design.md](design.md) and [Timing.lean](Timing.lean) against [.riela/workflows/copy-stalls/README.md](../../../.riela/workflows/copy-stalls/README.md), [.riela/workflows/copy-stalls/verify.py](../../../.riela/workflows/copy-stalls/verify.py), [AGENTS.md](../../../AGENTS.md), [.agents/skills/odin-package-design/SKILL.md](../../../.agents/skills/odin-package-design/SKILL.md), the existing importer and benchmark sources ([api.odin](../../api.odin), [pool.odin](../../pool.odin), [decisions/staging.odin](../../decisions/staging.odin), [gputest/command.odin](../../../gputest/command.odin), [benchmark/main.odin](../benchmark/main.odin), [benchmark/source.odin](../benchmark/source.odin), [benchmark/report.py](../benchmark/report.py), [benchmark/run.sh](../benchmark/run.sh)), the existing verification gates ([pixel_buffer/check.py](../../check.py), [optimization/check_common.py](../../optimization/check_common.py), [optimization/check_native.py](../../optimization/check_native.py), [optimization/check_mutations.py](../../optimization/check_mutations.py), [pass/boundaries.py](../boundaries.py)), and the fresh proof log (`.raven/copy-stalls-prove.log`) and contract stamp (`.raven/copy-stalls-contract.json`).

No blocking defects were found. The design is sound, conservative on attribution, faithful to the existing `import_copy` implementation, and ready for implementation.

Only `pixel_buffer/pass/stalls/design-review.md` was written.

---

## Proof & Contract Verification

- **Fresh proof log (`.raven/copy-stalls-prove.log`):**
  - `.raven/raven lean prove pixel_buffer/pass/stalls/Timing.lean` exited `0` with `axiom audit ok: pixel_buffer/pass/stalls/Timing.lean (77 declarations, 35 theorems, only propext/Classical.choice/Quot.sound)`.
  - `.raven/raven quint check pixel_buffer/optimization/staging.qnt` exited `0`.
- **Contract digest match (`.raven/copy-stalls-contract.json`):** Both `design.md` (`debe3610...0605d`) and `Timing.lean` (`77a42546...f15bc`) match the recorded proof-gate SHA-256 hashes verbatim.
- **Lean model audit ([Timing.lean](Timing.lean)):**
  - `Copy.Ordered` encodes all nine endpoint inequalities (`acq.lo ≤ resource.lo ≤ resource.hi ≤ lock.lo ≤ lock.hi ≤ upload.lo ≤ upload.hi ≤ unlock.lo ≤ unlock.hi ≤ acq.hi`) allowing zero-tick inner spans while enforcing containment and non-overlap.
  - `Copy.containment`, `Copy.partition`, `Copy.accounting`, and `Copy.audit` prove inner-span bounds, exact 5-gap partition (`charged + gaps = acq.ns`), `residual = gaps`, and residual uniqueness.
  - `frame_budget` proves `acq.ns + wait.ns ≤ frame.ns` for disjoint `acq` and `wait` intervals inside `frame` without assuming additivity or subtracting GPU time.
  - `ranked`, `same_rows`, `sorted`, `nearest_rank`, `selected_member`, `rank_order`, `percentile`, and `worst` prove permutation preservation, `(metric, frame ID)` tie-breaking, exact ceiling nearest-rank bounds for `0 < n` and `1 ≤ p ≤ 100` (giving 1-based ranks 50, 95, 100 for `n = 100`), whole-record membership, and last-ID tie selection for `worst`.
  - [design.md](design.md) accurately states the proof boundary (native placement, clock accuracy, parsing, cohort completeness, unique IDs, and report fidelity remain audited separately).

---

## Requirements & Code Alignment

- **Workload and baseline preservation:** Adds an opt-in speed driver in `pixel_buffer/pass/benchmark` with independent default-false compile-time switches for the driver and acquisition probes, leaving `pixel_buffer/pass/benchmark/run.sh`, existing CLI defaults, streams, report schema, and accounting builds untouched. Runs Direct-1 and Copy-1 at 1920 × 1080 (capacity 1, `.Allow_Copy`, 8,294,400-byte pre-warmup rendered equality checked within and across builds), with 10 warmup pairs (`-10..-1`) and 100 measured pairs (`0..99`) in alternating separate/shared order (`shared` iff `pair + slot` is odd, consistent across Odin and Python for negative and nonnegative `pair`).
- **Span placement against [pool.odin](../../pool.odin):** The four inner Copy spans map directly onto `import_copy`: Resource (`alloc_t0` after `staging_prepare` through hit lookup or eviction/allocation ending at the existing `opt_bench_record` boundary), Lock (immediately around `CVPixelBufferLockBaseAddress`), Upload (`upload_t0` through `copy_rows` or `replaceRegion` ending at the existing `opt_bench_record` boundary), and Unlock (immediately around `CVPixelBufferUnlockBaseAddress`), leaving checks, base-address lookup, staging commit, and ledger work outside those spans and rejecting the test-only `import_copy_unpooled` path if ever reached.
- **Bytes, pitch, and layout accounting:** Correctly distinguishes logical payload bytes (`4 × 1920 × 1080 = 8,294,400`) from padded source stride (`7700` bytes from `source.odin:64`, ruling out linear bulk copy), aligned linear destination pitch (`plan.dst_pitch`), and tiled `replaceRegion` (which has no observable physical destination stride).
- **Presence, GPU intervals, and statistical discipline:** Uses explicit absent markers rather than numeric sentinels, accepts present zero inner durations (matching M4's 24 MHz tick quantum on `.Hit` lookups), preserves `gt.gpu_interval` validity and zero-pair unavailability without aligning epochs or subtracting GPU from CPU, selects whole frames by nearest-rank `(total ns, frame ID)` and `(acquisition ns, frame ID)`, compares probe-on and probe-off builds separately, reports uncertainty/attribution limits, avoids speedup claims, and sets no machine-dependent speed thresholds.
- **Evidence and fail-closed controls:** Matches `verify.py`'s invocation with a pre-created empty evidence directory under `.raven/raven home`, clears inherited `MTL_DEBUG_LAYER` / `MTL_SHADER_VALIDATION` / `METAL_DEVICE_WRAPPER_TYPE` overrides (critical because `verify.py` sets `MTL_DEBUG_LAYER=1`), verifies clean streams, runs isolated negative fixtures and positive edge cases, restores and re-audits original evidence byte-for-byte, and prints `COPY_STALLS_OK` alone on its line only on complete success.

---

## Non-Blocking Implementation Notes

1. **Preserve existing `pool.odin` mutation anchors verbatim:**
   - [optimization/check_mutations.py](../../optimization/check_mutations.py) mutates `copy_rows(buf->contents(), base, w, h, pitch, plan.dst_pitch, plan.contiguous)` into `if prep.mode != .Hit {copy_rows(...)}` and mutates `mem.copy(dst_b[y * dst_pitch:], src_b[y * src_pitch:], int(row))` inside `copy_rows`. Keep `copy_rows` as a standalone void statement call and keep that `mem.copy` line verbatim and unique; record the executed linear branch (`linear_bulk` vs `linear_rows`) and actual copied bytes inside `copy_rows` under the compile-time probe `when` guard (and in the `.Tiled` branch directly from `region.size`). Also keep `retire_slot`, `destroy`, and `encode_draw` anchors untouched.
2. **Satisfy [pass/boundaries.py](../boundaries.py) import and build checks for `pixel_buffer/pass/benchmark`:**
   - `boundaries.py:check_imports()` rejects any `foreign` block or `metal`/`darwin`/`objc` import in any `pixel_buffer/pass/benchmark/*.odin` file except `source.odin`. Keep any ObjC runtime class-name check (to verify no `MTLDebug` validation wrapper is active in timed runs) in `source.odin`; device capabilities (`hasUnifiedMemory()`, `minimumLinearTextureAlignmentForPixelFormat(.BGRA8Unorm)`, `maxBufferLength()`) can be queried directly through `gpu.borrow_device(s.r)` without importing `Metal`.
   - Verify `pixel_buffer/pass/benchmark` still builds cleanly with `-vet -strict-style -warnings-as-errors` in both default configurations (`-debug -define:PIXEL_BUFFER_COUNTERS=true` and `-o:speed -define:PIXEL_BUFFER_COUNTERS=false`, with both new driver/probe switches `false`) and preserves the exact `boundaries.py` closure and `otool` allowlist.
3. **External-package visibility and clean compile-out of the `api.odin` probe surface:**
   - Because `pixel_buffer/pass/benchmark` is an external `package main` (unlike `benchmark_test.odin`), the opt-in probe registration/arm/consume/disarm surface in [api.odin](../../api.odin) cannot be `@(private)`. Wrap those opt-in declarations at file scope in `when <PROBE_CONFIG>` (default `false`) so they do not exist at all in default/shipping builds or the `probe-off` control build (verified with positive symbol detection on `probe-on` and zero references on `probe-off` and baseline), while keeping `OPT_BENCH`/`opt_bench_*` `@(private)` and unchanged in legacy behavior and adding zero imports to `api.odin` or `pool.odin` (required by `optimization/check_native.py:static_audit`).
   - Capture the four inner span endpoints in stack-local variables inside `import_copy` and publish into the scratch record once right before the final `.None` return, ensuring rollback/error paths cannot leave partial writes.
4. **Foreground `verify.py` stdout hygiene and round-trip GPU formatting:**
   - [verify.py](../../../.riela/workflows/copy-stalls/verify.py) scans `check.py`'s combined stdout/stderr for `(?i)failed assertion|command buffer error|metal validation error`. Keep `check.py`'s stdout clean of those strings (writing detailed command/fixture logs to files under the evidence directory) and reject any non-empty timed-binary stderr or `MTLDebug` class name.
   - Format valid GPU `f64` timestamps at exact round-trip precision (e.g., shortest round-trip `g` formatting rather than fixed `%.12f`) so round-trip re-parsing cannot lose precision or create artificial endpoint ties.
