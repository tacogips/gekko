# Diagnostic Targets and Synchronous Command Borrows — Design Review

## Verdict

**APPROVED** (`approved: true`).

All three blocking findings from the prior review have been resolved cleanly in [gputest/scopes/design.md](../../gputest/scopes/design.md). The revised design satisfies all three external consumer requirements, preserves `.MSAA4` and every existing `gputest` contract, keeps package boundaries and privacy intact, and defines unambiguous, checkable invariants shared across the Darwin wrapper, `gputest/lifecycle/lifecycle.odin`, `gputest/lifecycle.qnt`, `gputest/Readback.lean`, `gputest/replay/main.odin`, `gputest/consumer/main.odin`, and `gputest/check.py`.

## Reference Basis Audited

- Revised design: [gputest/scopes/design.md](../../gputest/scopes/design.md)
- Prior design review and design consistency log: [gputest/scopes/design-review.md](../../gputest/scopes/design-review.md), [.raven/scopes-design.PfYxUV7s/check.log](../../.raven/scopes-design.PfYxUV7s/check.log) (`.raven/diagnostic-scopes-check.log` and `gputest/scopes/review.md` absent)
- Existing `gputest` sources and tests: [gputest/types.odin](../../gputest/types.odin), [gputest/fixture.odin](../../gputest/fixture.odin), [gputest/command.odin](../../gputest/command.odin), [gputest/observe.odin](../../gputest/observe.odin), [gputest/sample.odin](../../gputest/sample.odin), [gputest/upload.odin](../../gputest/upload.odin), [gputest/gputest_test.odin](../../gputest/gputest_test.odin)
- Lifecycle, model, proofs, replay, consumer, and gate: [gputest/lifecycle/lifecycle.odin](../../gputest/lifecycle/lifecycle.odin), [gputest/lifecycle/lifecycle_test.odin](../../gputest/lifecycle/lifecycle_test.odin), [gputest/lifecycle.qnt](../../gputest/lifecycle.qnt), [gputest/Readback.lean](../../gputest/Readback.lean), [gputest/replay/main.odin](../../gputest/replay/main.odin), [gputest/consumer/main.odin](../../gputest/consumer/main.odin), [gputest/check.py](../../gputest/check.py)
- GPU/Metal and Odin `dev-2026-12` bindings: [gpu/pass.odin](../../gpu/pass.odin), [metal/renderer.odin](../../metal/renderer.odin), `vendor:darwin/Metal/{Metal,MTLDevice}.odin`

## Resolution of Prior Blocking Findings

1. **Metal capability predicates and acquisition precedence (`design.md:26-32`) — Resolved.**
   - Exact selectors are pinned and verified against Odin `dev-2026-12`: `f.renderer.device->supportsTextureSampleCount(4)` (`MTLDevice.odin:132-133`) for `.MSAA4` and `f.renderer.device->supportsFamily(.Apple1)` (`MTLDevice.odin:129-130`, `Metal.odin:768`) for `.Memoryless`, with `.Memoryless` storage (`Metal.odin:237`) and `.DontCare` load/store actions (`Metal.odin:842,848`).
   - Nil device yields `.Unavailable` without dispatch; only a `false` capability result (or the private incapability flag, without consuming fault counters) yields `.Unsupported`.
   - Precedence is pinned end-to-end: dry-run (`identity` -> `scope` -> `phase` -> `overflow` -> invalid `kind`/`axis_ok`) -> capability check (`.Unsupported`) -> early descriptor fault, texture acquisition, late descriptor fault/creation, retain, attachment validation, post-retain fault (`.Unavailable`), with partial rollback releasing retained `desc` before dropping owned `tex`.

2. **Ordered wrapper/model guards and active-scope rejection statuses (`design.md:40-62`) — Resolved.**
   - Rules 1–5 eliminate the wrapper-vs-model contradiction: inactive `Release_Color`/`Release_Diag` and empty `Discard`/`Close` return `.Ok`, and other empty command ops, inactive `Diag_Target`, and inactive/empty `Diag_Pass` return `.Phase` before following parent links or inspecting `f.scope`. Existing public `diagnostic_pass` early `.Phase` behavior (`command.odin:267-269`) is explicitly preserved.
   - All active-scope statuses are pinned: `Init` on live `F`, `Destroy`, live releases, `Make_Color`, `Make_Diag`, `Begin`, live nonempty `Diag_Pass`, and non-exempt command ops return `.Busy`; `Absent_Exit` and `Completed_Exit` distinguish unmatched (`.Phase`), wrong kind/command or active observer (`.Busy`), and inadmissible phase/inactive `F` (`.Phase`); designated `Observe_Enter` while `Observing` under `Absent` returns `.Phase`; unreserved scope entries order source conditions (`.Phase`) -> `observing_count != 0` (`.Busy`) -> nil callback (`.Bad_Input`).
   - `gpu_interval` (`Op.Interval` -> `.Busy` / `(0, 0, false)`), `read_upload_rgba8` (renderer check -> `.Busy`), `device_name` (renderer status -> `.Busy`), `clear_sync` (nonfinite `.Bad_Input` first, finite delegated to `begin`), and read-only `memory` are all explicitly specified.

3. **Lifecycle/ITF schema, `Outcome.Unsupported` routing, Lean guard table, and negative controls (`design.md:76-148`) — Resolved.**
   - Exact `Op` enum ordinals (`23..27`), wire names (`diag_target`, `absent_enter`, `absent_exit`, `completed_enter`, `completed_exit`), `Status.Unsupported (13)`, `Outcome.Unsupported (9)`, `lc.Scope` (`None=0, Absent=1, Completed_Borrow=2`), and added fields on `Fixture/F`, `Diag/D`, and `Input/A` match existing enum counts and avoid all field-name collisions.
   - `Outcome.Unsupported (9)` maps to `Status.Unsupported (13)` exclusively at `Make_Diag`'s outcome step and is rejected with `.Bad_Input` and zero effects before dispatch on all other ops in both Odin and Quint.
   - `Readback.lean main` emits `GUARD\t...` (11 columns, 2,808 keys: 8 ops × 9 phases × 3 scopes × 13 probes) after unchanged `ROW\t...` output, verified by `replay --guards FILE` (`0/2/3/1` exit codes) in both `-o:none` and `-o:speed`, preserving `deps-vectors` and `deps-replay` closures unchanged.
   - `CONTROLS` carries a per-control trace basename in `source_control`, clean originals run before all negative controls (moving malformed/mismatch replay probes to Gate 6), and the three new source mutations target the guard returns directly so `lc.invariant` stays enabled while producing exact status divergences (`3 -> 0`, `3 -> 0`, `13 -> 7`), alongside `f.scope_cmd_gen` ITF edit/delete and guard mismatch/truncation controls.

## Implementation Notes (Non-Blocking)

- In `lifecycle.odin` `Observe_Exit`, guard the `f.observing_count` decrement with `if f.observing_count > 0` so direct synthetic calls outside reachable traces cannot underflow `u64`.
- In `Readback.lean` and `replay --guards`, keep `Observe_Enter` ignoring `Input.callback_nil` (consistent with `design.md:96`, which restricts `callback_nil` to `Absent_Enter` and `Completed_Enter` and keeps `outcome = .Bad_Input` for `observe`).

## Required Repairs

None. Ready for implementation and full verification via `mise exec -- python -B gputest/check.py`.
