# macOS Status Items Review

## Verdict

**Approved.**

All three blocking findings from the prior review have been resolved and verified by a fresh, passing coordinator acceptance-gate run. The authoritative summary in [status-item-check.log](../.raven/status-item-check.log) (run directory `.raven/status-item.osb40l77`, 82 child commands, `RESULT PASS`, `FINAL EXIT STATUS 0`) is current against all 17 files under `status_item/` (every file mtime strictly predates the log). No files outside `status_item/` were modified by this work, and no new dependencies or git writes were introduced.

> Note on check log path: the prompt mentions `.raven/layout-check.log` (which belongs to the unrelated `layout/` package), while `runtimeVariables.log` provides `.raven/status-item-check.log`. This review inspected `.raven/layout-check.log` to confirm it is for `layout/`, and audited [status-item-check.log](../.raven/status-item-check.log), `.raven/status-item.osb40l77/manifest.json`, and all 82 individual child logs (`001-*.log` through `082-*.log`).

---

## Resolution of Prior Blocking Findings

| # | Prior Blocking Finding | Verified Resolution | Status |
| --- | --- | --- | --- |
| 1 | Missing universal Lean theorems (`design.md:111–121`) | [Contract.lean](Contract.lean) now proves universal statements by unfolding and structural induction (zero `sorry`/axioms): `choose_exhausted_none` and `chooseCode_exhausted` over arbitrary `List (Bool × Nat)` ([L117-L141](Contract.lean#L117-L141)); `icon_offset_bounded` ([L276-L285](Contract.lean#L276-L285)); `normalize_length_le`, `normalize_no_leading_sep`, `normalize_no_trailing_sep`, `normalize_no_consecutive_sep`, `normalize_ids_unique_nonzero`, and `normalize_row_kinds` via `goRows_spec`/`sectionOk_spec`/`allOk_spec` ([L368-L729](Contract.lean#L368-L729)); and route-membership invariant preservation `inv_publish`, `inv_detach`, `inv_pop`, `send_step_inv`, and `inv_send` ([L739-L820](Contract.lean#L739-L820)). All 42 required theorems are enforced in `REQUIRED_THEOREMS` in [check.py](check.py#L72-L84). `.raven/raven lean prove` audited 250 declarations / 126 theorems with only standard axioms and zero warnings (`004-lean-prove.log`). | Resolved |
| 2 | Missing `take_overflow` differential comparison and full guard-mask matrix (`design.md:120`) | `takeSlot` in [Contract.lean](Contract.lean#L229-L248) models the Observe busy guard, handle validity, and slot post-state (`take_returns_prior_and_clears`, `take_invalid_preserves`, `take_busy_preserves`, `take_keeps_fifo`). [Eval.lean](Eval.lean#L109-L115), [oracle/main.odin](oracle/main.odin#L177-L200) (calling `st.enter(r, .Observe)` and `st.take_overflow(r, h)`), and [check.py](check.py#L389-L399) add 192 `take` cases (all 16 guard masks × valid/invalid × empty/partial/full queue × both overflow bits) and expand `send` to all 16 guard masks (20,480 cases). All 24,207 corpus cases match Lean identically in both debug and speed (`006`, `010`, `013`). | Resolved |
| 3 | Missing native assertions in `hosted` (`design.md:61,149–151`) | [native_test.odin](native_test.odin) `hosted` now (a) installs and restores a non-nil transient host `NSMenu` fixture (`mainMenu`, [L249-L257](native_test.odin#L249-L257)) and verifies preservation across `attach`, `update`, `detach`, `begin_accessory`, and `pump_once`; (b) overwrites caller-owned mutable title, tooltip, row-title, row-flag, and pixel buffers after both `attach` and `update` and verifies native `NSButton`, `NSMenuItem`, `NSBitmapImageRep`, and delivered action ID retain the copied values ([L321-L371](native_test.odin#L321-L371)); and (c) tests both clearing orders (`both -> image-only -> neither` and `both -> title-only -> neither`) asserting `imagePosition` on all four states plus `isTemplate == false` and `isTemplate == true` ([L415-L429](native_test.odin#L415-L429)). | Resolved |

Additionally, prior non-blocking hardening items in [native.odin](native.odin) were addressed: `imp_dealloc` and `imp_witness_dealloc` restore `context = runtime.default_context()` ([L382,L394](native.odin#L381-L408)), and `make_image` uses an overflow-safe `plane / h < stride` check ([L210](native.odin#L210)).

---

## Verification Evidence Audited (`.raven/status-item.osb40l77`)

- **Toolchain (`001`–`003`):** `odin dev-2026-12-nightly:709b1cf`, `quint 0.35.0`, `lean 4.36.0` on `macOS-26.5.2-arm64`.
- **Lean proofs & differential oracle (`004`–`013`):**
  - `004-lean-prove.log`: `axiom audit ok: status_item/Contract.lean (250 declarations, 126 theorems, only propext/Classical.choice/Quot.sound)`, exit `0`.
  - `005-lean-olean.log`: `definition audit ok: ./status_item/Contract.lean (250 declarations, only propext/Classical.choice/Quot.sound)`, exit `0`.
  - `006-lean-eval.log`: `lean -DwarningAsError=true --run status_item/Eval.lean`, `EVAL cases=24207`, exit `0`.
  - `007`–`013`: `status_item/oracle` builds with `-vet` in debug and speed, links only `/usr/lib/libSystem.B.dylib`, and matches all `24,207` Lean outputs exactly (`att: 384`, `fifo: 304`, `guard: 80`, `icon: 456`, `norm: 2081`, `reuse: 6`, `sel: 192`, `send: 20480`, `take: 192`, `upd: 32`) with zero tracked memory errors.
- **Package boundaries, `-vet` builds & visibility (`014`–`027`):**
  - `deps.py` (through the `-vet` wrapper) and `-export-dependencies:json` confirm exact local closures: `state` (`status_item/state`), `facade` (`status_item`, `status_item/state`), `oracle` (`status_item/oracle`, `status_item/state`), `replay` (`status_item/replay`, `status_item/state`, `vendor/raven/quint-odin`), and `example` (`status_item/example`, `status_item`, `status_item/state`).
  - No `window`, `metal`, `ui`, `bridge`, `text`, or `ime` edges; no reverse edges from `window` or `metal` (`023`–`024`).
  - External negative visibility builds (`025`–`027`): baseline passes (`exit 0`), `si.g_registry` and `si.g_target_class` both fail (`exit 1`) with `'...' is not exported by 'si'`.
- **Odin tests in debug and speed (`028`–`039`):**
  - All runs use `-vet -define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_CLIPBOARD=false`.
  - `status_item/state` (13 tests, worker threads), `status_item.worker_rejection` (1 test, worker thread), and the 4 isolated main-thread scenarios (`hosted`, `fresh_accessory`, `fault_injection`, `stress_witness`, 1 test each with `ODIN_TEST_INLINE=true`) all exit `0` with zero memory diagnostics, balanced retain/release and registration counts, and matching deallocation witnesses (`Menu`, `Image`, `Target`).
- **External consumer (`040`–`045`):**
  - `status_item/example` imports only `status_item` (`../`) plus `core:fmt`/`core:mem`/`core:os`, links AppKit/Foundation/CoreGraphics/CoreFoundation/libobjc/libSystem without Metal/MetalKit/QuartzCore (`041`, `044`), and passes `--smoke` in debug and speed (`SMOKE ok=1 steps=27 failures=0 updates=8`, zero leaks).
- **Quint model & ITF replay (`046`–`072`):**
  - `quint typecheck status_item/lifecycle.qnt` exits `0` (`046`).
  - 6 directed scenarios (`capacity`, `rollback`, `routes`, `fifo`, `callback`, `reset`) via `--backend rust --invariant safe --observation <scenario>Done` all match 100% (183 transitions) (`047`–`052`).
  - 100 random traces (seeds `20261215` and `20261216`, 50 each × 60 steps = 6,000 transitions) (`053`–`054`).
  - `status_item/replay` builds in debug and speed (`otool -L` confirms `libSystem.B.dylib` only), replays all 6 directed traces (`REPLAY traces=6 steps=183 updates=3 ops=13 pairs=27`) and all 100 random traces (`REPLAY traces=100 steps=6000 updates=10 ops=13 pairs=34`) with zero leaks (`055`–`062`).
  - Baseline + 9 negative ITF variants all fail as expected (`exit 1`) with matching diagnostics (`063`–`072`).
- **Negative controls after clean baseline (`073`–`082`):**
  - `lean-false-theorem` (`073`): exit `1`, type mismatch at `Contract.lean:44` (`publish_serial_gt`).
  - `oracle-decision-flip` (`074`–`077`): pristine matches all 24,207 Lean lines; mutant diverges on 40 `send` cases (`out=3` vs `out=4`).
  - `itf-post-state` (`078`): exit `1`, `field res: expected 7 actual 16` at step 15.
  - `stale-token-guard` (`079`–`082`): staged sources verified via `-export-dependencies:json` (excluding checkout files) and SHA-256 change; pristine passes `routes`, mutant exits `1` with `field res: expected 11 actual 16` at step 9.
- **Safety & scope compliance:** Main-thread preflight (`pthread_main_np() == 1`), no `initWithOdinString`, explicit non-nil empty `NSString`, no Odin pointers in ObjC objects, exact identity routing with zero messages to `sender`, bounded storage, transient test fixtures with deferred cleanup, no screen capture, accessibility automation, network, user preferences, permanent status items, private APIs, or Metal imports.

---

## Non-Blocking Notes

1. **Combined compile+run timeout for native scenarios ([check.py](check.py#L728-L735)):** `odin test` compiles and runs in one invocation under a 300s child timeout (documented in [implementation.md](implementation.md#L148-L150)); actual scenario runtimes are 0.16s–1.9s. Separating `-build-mode:test` compilation from execution would allow enforcing the 30s run timeout directly.
2. **Stale worker status headers ([implementation.md](implementation.md#L6-L28), [tests.md](tests.md#L3-L10)):** Both worker notes retain pre-run "UNVERIFIED" headers written before the coordinator executed `.raven/status-item.osb40l77`; `.raven/status-item-check.log` is the authoritative passing record.
3. **Minor gate-tightening opportunities:** `control_oracle` ([check.py](check.py#L961-L976)) could use distinct `.deps.json` paths and verify staged sources/digest on the mutant build (matching `control_stale`), and `routes` in [lifecycle.qnt](lifecycle.qnt#L313-L318) could optionally add a separator-row send (`send:13`, already covered in Lean, oracle, `state_test.odin`, and `native_test.odin`).
