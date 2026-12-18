# Native Backing Scale Fixture — Final Review

## Verdict

**APPROVE** (`approved: true`).

All implementation, proof, Quint replay, consumer, control-gate, package-boundary, and test requirements in `.riela/workflows/window-fixture/README.md`, `window/fixture/design.md`, `window/fixture/proofs/Fixture.lean`, `window/fixture/scale.qnt`, `.riela/workflows/window-fixture/verify.py`, and `.agents/skills/odin-package-design/SKILL.md` are satisfied. Every blocking defect and hygiene note from the prior review has been resolved, and the fresh verification run (`.raven/window-fixture-verify.log`) passed end to end after all source edits.

---

## Diff Scope & Contract Integrity

- **Baseline & isolation:** Working tree `git diff` against HEAD (`da6b97b`, built on base `8662156` adding only `.riela/workflows/window-fixture/`) is empty. All new files live exclusively under `window/fixture/` (`git status --short` reports only `?? window/fixture/`). No production `window`, existing test, vendor, tool, or workflow files were edited. No leftover transient `.log` files exist under `window/fixture/`.
- **Contract immutability:** SHA-256 digests of `window/fixture/design.md` (`039ed501...`), `window/fixture/proofs/Fixture.lean` (`a0681287...`), and `window/fixture/scale.qnt` (`78cce778...`) match `.raven/window-fixture-contract.json` exactly.
- **Package boundary & visibility:**
  - `python -B .agents/skills/odin-package-design/scripts/darwin_imports.py . --portable window/fixture/policy --portable window/fixture/replay --portable window/fixture/vectors`: exit 0 across 191 production files.
  - `python -B .agents/skills/odin-package-design/scripts/deps.py window/fixture/consumer --require window/fixture --require window --forbid-tests-under window`: exit 0 (closure: `metal`, `window`, `window/backdrop`, `window/fixture`, `window/fixture/consumer`, `window/fixture/policy`, `window/retirement`).
  - Every declaration in `window/fixture/native.odin` and every internal helper, constant, type, and fault-injection seam (`Ops`, `Obs`, `Sample_Outcome`, `f_*`, `tick_trampoline`, etc.) in `window/fixture/fixture.odin` is `@(private)`. Only the public contract (`Status`, `Cleanup`, `Source`, `Report`, `Fixture`, `begin`, `observe_draw`, `poll`, `finish`, `cancel`, `close`, `install_tick`) is exported.
  - `window/fixture/consumer/main.odin` makes no AppKit, MetalKit, Objective-C, or layer calls.

---

## Fresh Verification Log & Evidence Audit

`.raven/window-fixture-verify.log` (`2026-12-18 17:36:02`) is strictly newer than every file under `window/fixture/` (latest source/doc edit `2026-12-18 17:28:31`). Every command in `.riela/workflows/window-fixture/verify.py` ran to completion with exit 0 and zero Metal validation diagnostics:

1. **Lean proof audit:** `.raven/raven lean prove window/fixture/proofs/Fixture.lean` — exit 0 (`74 declarations, 23 theorems, only propext/Classical.choice/Quot.sound`).
2. **Quint typecheck:** `.raven/raven quint check window/fixture/scale.qnt` — exit 0.
3. **Consumer dependency closure:** `deps.py window/fixture/consumer --require window/fixture --require window --forbid-tests-under window` — exit 0.
4. **Fixture unit tests (`-vet -o:none` and `-vet -o:speed`, `ODIN_TEST_RANDOM_SEED=12345`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`):** 95/95 tests pass at both optimization levels, exit 0, zero leaks or bad frees.
5. **Window regression suite (`-vet -o:none` and `-vet -o:speed`, inline 1 thread, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `MTL_DEBUG_LAYER=1`):** 224/224 tests pass at both optimization levels, exit 0.
6. **Independent real-window consumer (`-vet -o:none` and `-vet -o:speed`, `MTL_DEBUG_LAYER=1`):** exit 0 at both optimization levels with exact `FIXTURE_CONSUMER_OK presented=1 restored=1`:
   - Native scale (`2x`): live `Ready` presentation (`points=413x721 pixels=826x1442 revision=3`, finite positive `presentedTime`), `finish`, and verified restoration (`status=Restored cause=Complete restoration=Restored verified=true`, settled failure-free GPU counters).
   - Other scale (`1x`): explicit `status=Restored cause=Unavailable source=none verified=true` recovery presentation plus separate `fixture missing scale=1 coverage unavailable (display of requested scale not attached)` record; missing scale is never counted as presented.
7. **Quint trace replay:** `.raven/raven quint test window/fixture/scale.qnt safe 100 60 12345` (`RAVEN_RUNNER=window/fixture/replay`) — exit 0, `No violation found`, `Replayed 100 traces`.
8. **Differential & mutation controls:** `python -B window/fixture/controls.py ...` — exit 0, single `FIXTURE_CONTROLS_OK`:
   - 15 input files hashed before and after, verified unchanged.
   - Clean 42-key Lean/Odin differential pass (`lean --run window/fixture/proofs/Fixture.lean` vs `window/fixture/vectors` receiving only the 14 input columns).
   - `replay --directed` (all 6 Quint directed runs) and `replay --negative` (missing `px` rejected, mutated `status` caught) exit 0.
   - Three isolated single-site mutations on `window/fixture/policy/policy.odin` (`pixel-equality`, `frame-equality`, `sequence-freshness`) each compile and run cleanly with exact pinned mismatch counts (`12`, `3`, `2`, pairwise distinct) AND cause `replay --directed` to reject with exact exit code `1` (inspected in the per-mutant logs: clean `directed check failed: <case>` messages, no compile failure, crash, usage error, leak exit, or timeout).
   - Byte-for-byte policy restoration verified by SHA-256 and clean 42-key differential re-pass.

---

## Resolution of Prior Review Findings

1. **Manually scaled views rejected at `begin` and mid-leg:** `window/fixture/fixture.odin` now requires `snap.auto_ok && snap.auto_resize` in `begin` (failing closed with `.Unsupported`, `begin_diag` bit `1024`, zero state mutation, and prior terminal report preserved) and in `resolve_sample` (`ok64` and `out.original`). `fw_setup` defaults `auto_resize = true`, and `adapter_begin_guards`, `begin_validation_preservation_matrix`, and `allocation_failure_begin_preservation_and_cross_decode` pin same-scale, moved, and mid-leg `true -> false` rejections.
2. **Package-private native & fault-injection seams:** All declarations in `window/fixture/native.odin` and all non-public declarations in `window/fixture/fixture.odin` (including `Ops`) are `@(private)`.
3. **Previously omitted `design.md` test cases:** Covered deterministically under `odin test window/fixture`:
   - `policy_reverse_direction_2x_to_1x_to_2x` and `adapter_reverse_direction_2x_to_1x_to_2x` (`2x -> 1x -> 2x` move/redraw order, exact `320x180` at `Ready`, exact `640x360` at `Restored`, balanced retains).
   - `adapter_wrong_pixel_h_seek_and_restore` (wrong `pixel_h` rejected on both seek and restore legs).
   - `adapter_changed_origin_and_screen` (changed `frame.x`/`frame.y` with `sample_diag` bit `256` and changed `screen_id` with both screens attached with `sample_diag` bit `128`, on both legs).
   - `adapter_repeated_stale_revision_and_sequence` (repeated stale revisions and reused stale sequences across `observe_draw` + `poll`, releasing candidates on every retry).
4. **Prior hygiene notes:** `window/fixture/design-check.log` removed; premature pre-validation `f.self = f` write removed from `begin`; `controls.py` requires exact exit code `1` for mutant `replay --directed` rejection; `replay/main.odin` formats `"directed check failed: %s"`; `implementation.md` documents `close(f, nil)` for windowless terminal-report reads.

---

## Claim Separation & Downstream Acceptance Boundary

Model/proof evidence (Lean predicates and theorems, Quint `safe` invariant and 100-trace replay), deterministic fake-ops adapter tests (95 unit tests), and live native AppKit/Metal consumer runs (`FIXTURE_CONSUMER_OK presented=1 restored=1`) are kept strictly separate. As documented in `window/fixture/design.md` and `window/fixture/implementation.md`, the single-scale host consumer protocol pass (`2x` presented and verified-restored, `1x` explicitly reported `Unavailable` with verified recovery) satisfies fixture protocol verification while leaving downstream dual-scale pixel-capture acceptance outstanding until run on a host with both `1x` and `2x` displays attached.
