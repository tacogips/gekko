# Pasteboard Review

## Verdict

**Approved.**

All three findings from the previous review have been resolved cleanly, and the current verification run in `.raven/pasteboard-check.log` (evidence `.raven/pasteboard.o43dvj3h/`, `manifest.json` `overall_exit: 0`, 62/62 commands complete and matching expected exit status, strictly newer than every file under `pasteboard/`) passes across `-o:none` and `-o:speed` with full correspondence across implementation, tests, Lean proofs, Quint Rust-backend replay, isolation checks, and mutation controls.

---

## Resolution of Previous Review Findings

1. **`nil types` / `pasteboardItems` metadata fallback (`pasteboard/design.md:42,59`, `pasteboard/pasteboard.odin:255-279`, `pasteboard/pasteboard_test.odin:30-68`) — Resolved:**
   - Extracted pure `@(private) classify_meta(types_nil, has_type, items_nil: bool, item_count: u64) -> Meta` and delegated to it from `observe_meta`, preserving short-circuiting (`pasteboardItems` queried only when `types == nil`; `count` queried only when `items != nil`).
   - Covered by two unit tests (`meta_classifier_covers_nil_types` and exhaustive `meta_classifier_matches_independent_table` over all 8 boolean masks × `{0, 1, 2, CAP, max(u64)}`), executed in both `-o:none` and `-o:speed` (`019-unit-none.log`, `020-unit-speed.log`: 10/10 tests pass).
   - Pinned by `pasteboard/check.py:250-251` so `observe_meta` cannot drop delegation to `classify_meta`.

2. **Lean read-ownership theorems (`pasteboard/design.md:68`, `pasteboard/Bounds.lean:157-216`) — Resolved:**
   - Extended `read_no_allocation_before_alloc` to cover `step = 3` (native failure: metadata failure, advertised nil data, nil nonempty bytes) alongside `step = 1, 2, 4`.
   - Added `read_missing_allocator_no_allocation` (`hasProc = false → acq = 0`), `read_short_block_freed_once` (`= ⟨5, 1, 1, 0⟩`), `read_invalid_after_copy_freed_once` (`= ⟨6, 1, 1, 0⟩`), and `read_acquired_rejection_is_one_free` (`(step = 5 ∨ step = 6) → 0 < acq → acq = 1 ∧ freed = 1 ∧ trans = 0`).
   - Verified by `.raven/raven lean prove pasteboard/Bounds.lean` (`013-lean-prove.log`: `116 declarations, 50 theorems, only propext/Classical.choice/Quot.sound`) and `lean -DwarningAsError=true` (`014-lean-olean.log`, exit 0), with all eight read-ownership theorem names and step-3 coverage pinned in `pasteboard/check.py:233-247`.

3. **Multibyte cap boundary in both directions (`pasteboard/design.md:61`, `pasteboard/native/main.odin:535-563`) — Resolved:**
   - `case_invalid_and_caps` now verifies `multibyte(5592405, tail)` (`CAP - 1`, `CAP`, `CAP + 1` bytes) on write, read-back (`pb.read_text` exact byte equality for `len <= CAP`), and native-seeded read (`pb.read_text` exact byte equality for `len <= CAP`; `(nil, false, .Too_Large)` with `pa.calls == 0` at `CAP + 1`).
   - Confirmed executed in both `-o:none` and `-o:speed` (`022-native-run-none.log`, `039-native-run-speed.log`: `CASE invalid_and_caps PASS`, `allocations=1631 frees=1631 outstanding=0`, up by +4 balanced read allocations from the prior 1627 baseline).

---

## Evidence Audit (`.raven/pasteboard-check.log` and `.raven/pasteboard.o43dvj3h/`)

- **Currency & log completeness:**
  - Latest source/doc mtime in `pasteboard/` is `pasteboard/tests.md` (`1797330510.111`).
  - `.raven/pasteboard.o43dvj3h` started at `1797330537.164` (`manifest.json` `started`) and finished at `1797331079.295` (`manifest.json`), with `.raven/pasteboard-check.log` at `1797331079.313`.
  - Top-level `.raven/pasteboard-check.log` confirms both `odin test pasteboard -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` (10/10 tests, exit 0) and `python -B pasteboard/check.py` (`PASS`, exit 0).
  - All 62/62 individual logs in `.raven/pasteboard.o43dvj3h/logs/` end with `--- EXIT <rc> ---` and match `expected_failure`.
- **Toolchain & scratch isolation (`001`–`003`, `manifest.json`):**
  - macOS Darwin, Odin `dev-2026-12-nightly:709b1cf`, Quint `0.35.0`, Lean `4.36.0` (mise toolchain prioritized over elan shim), executable local `.raven/raven`.
  - Scratch isolated via `scripts/odin_paths.py` (`run.*` cleaned on exit); persistent evidence retained under `.raven/pasteboard.o43dvj3h/`.
- **API surface, dependencies & linkage (`004`–`012`, `023`, `026`, `040`, `043`):**
  - Public exports are strictly `Error`, `read_text`, `write_text`; negative consumer (`012`) fails with `Error: 'acquire_board' is not exported by 'pb'`.
  - Normal `pasteboard` (`-build-mode:obj`) and `pasteboard/consumer` build with `-vet` in `-o:none` and `-o:speed` and are never executed.
  - `deps.py` (`010`, `011`) reports only `metal`, `pasteboard`, `paths` (solely via `text/interleave_test.odin`), `text` (plus `pasteboard/consumer` for the consumer)—zero `ime`, `window`, `bridge`, `ui`, or `vendor/raven` imports in production or consumer.
  - `otool -L` on normal consumer, staged consumer, and native binaries links only `/usr/lib/{libobjc.A,libSystem.B}.dylib` and `/System/Library/Frameworks/{AppKit,CoreFoundation,CoreGraphics,Foundation,QuartzCore}`.
- **Implementation correspondence (`pasteboard/pasteboard.odin` vs `design.md` and `.raven/pasteboard-reference/odin`):**
  - `pthread_main_np() == 1` checked before cap, UTF-8 scan, allocator inspection, `NS.scoped_autoreleasepool()`, and `acquire_board()`.
  - Uses `public.utf8-plain-text` `NSData` (`dataForType:` / `setData:forType:`), reusing `text.utf8_strict_valid` and `text.MAX_TEXT_BYTES` (`1 << 24`, inclusive), preserving multiline text, embedded NUL, BOM, literal U+FFFD, combining sequences, and astral scalars.
  - Owned `+1` `NSString` (`make_type`), owned `+1` `NSData` (`alloc/init` for empty, `initWithBytes:length:` for nonempty), and retained `nsdata` all have paired deferred `release` calls executing before autorelease pool drain.
  - Nonempty read storage uses `runtime.mem_alloc_bytes`, inspects `allocator.procedure != nil` only after absent/empty, checks `aerr == nil && len(buf) == count && raw_data(buf) != nil`, frees any rejected owned block once with `len(buf)`, copies, validates UTF-8, and frees on `.Invalid_UTF8`.
  - Validates before `clearContents`; documents and enforces the non-atomic post-clear publication failure contract. Zero package-level mutable state, zero `context.` use, zero clipboard policy/callbacks/caching/app dependencies.
- **Unit, native & external consumer execution (`019`–`026`, `038`–`043`):**
  - Staged `odin test` (`019`, `020`) with `-vet`, `-o:none` and `-o:speed`, `-define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`: 10/10 tests pass with zero leaks or bad frees.
  - Staged native harness (`022`, `039`): 12/12 cases pass in both modes, `boards=11 released=11`, `allocations=1631 frees=1631 outstanding=0 code=0`, `CHURN iterations=1500 bytes=65536 growth=327680 / 393216 limit=33554432 retain_delta=0`. Covers absence, ownership churn, present-empty vs Unicode values, `ime.ns_to_utf8`/`setString:forType:` interop, mutation independence, two-copy lifetime after pool drain and `releaseGlobally`, allocator doubles (fail-first, zero, nil-block, short-block, zero-call absent/empty), invalid UTF-8 both ways with unchanged board snapshot, ASCII and multibyte cap boundaries both ways, worker rejection with zero lookups, one-shot suppressed publication + recovery, classifier probes, and unbound nil board.
  - Staged external consumer (`025`, `042`): `CONSUMER allocations=20 frees=20 outstanding=0 code=0` in both modes, exercising only the public API on a bound disposable board.
- **Lean proof & Odin guard-table comparison (`013`–`015`, `027`–`028`, `044`–`045`):**
  - `.raven/raven lean prove pasteboard/Bounds.lean` (`013`): 116 declarations, 50 theorems, standard axioms only.
  - `Bounds.olean` (`014`): compiles cleanly under `-DwarningAsError=true`.
  - Independent check confirms all 1,864 rows in `015-lean-eval.log`, `028-compare-none-run.log`, and `045-compare-speed-run.log` match 100% row-for-row with zero mismatches and agree with `check.py`'s independent `read_model`.
- **Quint model & replay (`016`–`018`, `029`–`037`, `046`–`054`):**
  - `.raven/raven quint check` passes (`016`); Rust backend emits 1 directed trace (`017`, 21 states, seed 1, covering 12/12 required outcomes) and 60 random traces (`018`, 2,460 states, seed 12345, covering all 7 actions: `init=60`, `read=394`, `external=467`, `write_bad=456`, `write_fail=430`, `write=452`, `read_fail=201`).
  - Staged replay (`-vet -vet-packages:main,pasteboard` for pinned `vendor/raven/quint-odin`) passes directed and random suites in both `-o:none` and `-o:speed` with independent native `observe_id`, per-trace `releaseGlobally` teardown, and zero leaks.
  - All 6 negative traces (`column`, `unknown`, `empty`, `no-init`, `bad-initial`, `malformed`) fail with exact expected diagnostics in both modes.
- **Mutation controls & source pin (`055`–`062`):**
  - Executed strictly after passing baseline in both modes; all 4 mutants killed by their specific expected assertions:
    - `strict-cap` (`055`–`056`): builds, emits 1,864 rows, differs exclusively at `n=16777216` (49 rows, including `('cap', 'n=16777216')`).
    - `empty-as-absent` (`057`–`058`): builds, reaches `NATIVE` summary, fails `empty_and_values` with `FAIL empty_and_values: present empty: None false`.
    - `leaked-retain` (`059`–`060`): builds, reaches `NATIVE` summary, fails `ownership_churn` with `peak RSS grew by 72515584 bytes over 1500 iterations`.
    - `leaked-data` (`061`–`062`): builds, reaches `NATIVE` summary, fails `ownership_churn` with `peak RSS grew by 98074624 bytes over 1500 iterations`.
  - All 10 pinned source, template, Lean, and Quint files verified byte-identical after mutations.

## Non-Blocking Notes

- Worker handoff headers in `pasteboard/implementation.md` and `pasteboard/tests.md` reflect the restricted-shell worker state prior to coordinator verification; `.raven/pasteboard-check.log` and `.raven/pasteboard.o43dvj3h/manifest.json` are the authoritative passing verification record for the current tree.
- `Probe_Alloc` `.Short` mode in `pasteboard/native/main.odin:215-221` validates `outstanding == base` and zero bad frees; asserting `old_size == size - 1` inside `.Free` would further tighten the test double (`pasteboard.odin:319` already passes `len(buf)`).
