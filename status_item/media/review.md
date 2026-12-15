# Status Item Multi-Resolution Media and Long Tooltips — Implementation Review

## Verdict

**Approved.**

Full diff inspection against [status_item/design.md](../design.md), [status_item/media/design.md](design.md), [status_item/media/design-review.md](design-review.md), and the task contract — together with an independent audit of the fresh foreground verification run in `.raven/status-item.e3afguhg` (logged in .raven/status-media-check.log and `.raven/status-item-check.log`) — confirms that all three blocking defects from the prior review are resolved and no blocking defects remain.

---

## Resolution of Prior Blocking Findings

1. **`state.valid_text` pointer-end wrap guard and `forged_descriptors` wrap tests — Resolved**
   - [state.odin](../state/state.odin#L161-L175) now rejects `!slice_span_ok(n, raw_data(s), 1)` in `valid_text` before scanning for NUL or calling `utf8.valid_string(s)`.
   - [media_test.odin](../state/media_test.odin#L138-L148) tests pointer-end wrap (`~uintptr(0) - 3`, len `8`) across `valid_string`, `valid_tooltip`, `Spec{title/tooltip}`, and row titles in `normalize`, and [media_test.odin](../state/media_test.odin#L205-L218) tests wrapping pixel slices on legacy icons, strip pair members, and row pairs. Both debug and speed test suites pass with zero memory errors.
2. **Plan clearing on rejection in `normalize_budget`, `prepare_attach`, and `prepare_update` — Resolved**
   - [state.odin](../state/state.odin#L347-L351) zeroes `p^ = {}` on entry and via `defer if !ok { p^ = {} }` on every failure return in `normalize_budget` (using `cost_ok` at [state.odin](../state/state.odin#L378-L379) to avoid shadowing named result `ok`).
   - [state.odin](../state/state.odin#L498-L515) calls `abort(c)` at the entry of `prepare_attach` and `prepare_update`, guaranteeing reused `Candidate` plans are cleared even on pre-validation failures (`Capacity`, `Invalid_Handle`, `Serial_Exhausted`).
   - [media_test.odin](../state/media_test.odin#L169-L172), [L201-L204](../state/media_test.odin#L201-L204), [L456-L464](../state/media_test.odin#L456-L464), and [L506-L509](../state/media_test.odin#L506-L509) explicitly assert `p.n == 0`, `p.rows[0].title == ""`, and `pair_absent(p.rows[0].images)` after rejected `normalize` / `validate_spec` calls.
3. **Row-scoped `control_second_rep` mutation control — Resolved**
   - [check.py](../check.py#L1463-L1488) now mutates only the row-image call site in `build_menu` ([native.odin](../native.odin#L652): `img := make_pair_image(f.images, g.space)` → `img := make_image(f.images.one, g.space)`), verifies pristine baseline pass (`121-control-media-second-rep-baseline.log`), requires a row-indexed `\[\d+\]: 1 representations, want 2` failure in the mutant, and rejects any button-strip `[-1]` failure.
   - Inspected `.raven/status-item.e3afguhg/logs/123-control-media-second-rep-mutant.log`: exit 1, zero `[-1]` failures, exact row diagnostics (`large attach [0]: 1 representations, want 2`, `0 representations match 220x36`, etc.), and no memory leaks or crashes.

---

## Independent Verification Audit

- **Freshness and source integrity:** All 24 pinned files under `status_item/` match their SHA-256 digests in `source_inventory_before` and `source_inventory_after` of `.raven/status-item.e3afguhg/manifest.json` and .raven/status-media-check.log. `.raven/status-item-check.log` matches `.raven/status-item.e3afguhg/summary.log` identically. All 123 foreground commands completed with zero anomalies, timeouts, or unexpected signals (`overall_exit: 0`, `RESULT PASS`, `FINAL EXIT STATUS 0`). The private scratch directory under `.raven/status-item.e3afguhg/build-root/` was removed cleanly at exit.
- **Scope, package boundaries, and visibility:** All modifications are confined to `status_item/`. Reviewed imports (`IMPORTS`), `-vet` dependency closures (`deps.py` + compiler `-export-dependencies:json`), `otool -L` checks (headless `oracle` and `replay` link only `libSystem.B.dylib`; native `example` links AppKit/Foundation/CoreGraphics/CoreFoundation and no Metal/GPU frameworks), reverse-edge checks (`window`, `metal`), structural borrowed-data checks on `Graph`/`Slot`/`Route`/`Registry`/`Event`/`Token`, and negative visibility builds (`g_registry`, `g_target_class`) all passed.
- **Public API and validation contract:** `Icon` and the 8 facade procedures are unchanged; `Image_Pair :: struct { one, two: Icon }` is exported on `state` and `status_item`; `images: Image_Pair` is appended to `Spec` and `Row`; `MAX_STRING = 1024`, `MAX_TOOLTIP = 16384`, `MAX_STRIP_W = 4096`, `MAX_STRIP_H = 512`, `MAX_DIM = 512`, and `MAX_IMAGE_BYTES = 16 MiB` match design. Checked widened `u64` arithmetic and `icon_length` sentinel (`U64_MAX`) guard all extent and length checks; 16 MiB aggregate budget covers legacy icon, strip pairs, and all action rows across sections before any native allocation.
- **Lean proofs and differential oracle:** `.raven/raven lean prove status_item/Contract.lean` and `.raven/raven lean olean` passed with zero warnings, 144 theorems (65 required), and only standard axioms (`propext`, `Classical.choice`, `Quot.sound`). `Eval.lean` and production `oracle/main.odin` agreed identically across all 11,496 cases (`media`: 281 cases across all 16 groups with both positive and negative outcomes per group) in debug and speed with zero memory errors.
- **Quint and ITF replay:** `quint typecheck status_item/lifecycle.qnt` passed (after renaming local `put` → `record_op`). All 7 directed scenarios (including `media`, seed 17, 53 steps, `mediaDone`) and 100 random traces (seeds `20261215` and `20261216`, 60 steps each, exercising spec kinds 7–10 across `attach`, `update`, and `prepfail`) replayed cleanly through production `state` in debug and speed (`REPLAY traces=7 steps=236` and `REPLAY traces=100 steps=6000`), alongside all 9 negative ITF replay tests.
- **Portable, external consumer, and isolated native AppKit tests:**
  - `status_item/state`: 21 tests (`state_test.odin` + `media_test.odin`) passed in debug and speed with fatal memory tracking (including fixing the pre-existing `independent_slots` lifetime precondition).
  - `status_item/example --smoke`: passed in debug and speed (`MEDIA_SMOKE ok=1 steps=8 failures=0`, `SMOKE ok=1 steps=31 failures=0 updates=4`, zero leaks; fixed pre-existing double-toggle bug in `smoke()` and updated `check.py` to require `updates == 4`).
  - `status_item` native scenarios (`worker_rejection`, `hosted`, `fresh_accessory`, `fault_injection`, `stress_witness`, `media_content`, `media_actions`, `media_faults`): each compiled via `odin build -build-mode:test` (300 s ceiling) and executed in its own main-thread process (30 s watchdog) in both debug and speed, verifying exact straight RGBA8 bytes of both representations (1533×18 / 3066×36 strip + 9 disabled 110×18 / 220×36 rows + translucent asymmetric small patterns), 15,950-byte and 16,384-byte UTF-8 tooltip round-trips after scribbling and freeing caller buffers, `NSImageScaleNone`, owned `NSMenu` `performActionForItemAtIndex:`, stale/foreign/disabled/retired target-row challenges, callback update/detach/reuse, exhaustive `1..N` + `N+1` fault injection across attach/update seams, and balanced retain/release, status registration, and `.Image`/`.Menu`/`.Target` deallocation witness counters.
- **Mutation controls (9 of 9 passed):** `lean-false-theorem`, `oracle-decision-flip`, `itf-post-state`, `stale-token-guard`, `media-pair-geometry` (2 group-3 diffs), `media-late-row-debit` (7 group-15 diffs), `media-tooltip-limit` (16385-byte test failure), `media-abort-loses-queue` (step 7 `prepfail` `field q[0]` mismatch), and `media-second-rep` (row-only `1 representations, want 2` failure). Every staged control ran pristine baseline first, verified exact single-file digest change and staged-only compiler dependency paths, and failed solely on its intended diagnostic.

---

## Non-Blocking Notes

1. **Minor test hardening opportunities (`native_test.odin`, `media_test.odin`):**
   - `verify_large` ([native_test.odin](../native_test.odin#L932-L958)) checks `imagePosition`, image bytes, and tooltip bytes on the large fixture while `imageScaling == NS.UInteger(IMAGE_SCALE_NONE)` is checked in `check_button` on the small fixture (and set unconditionally in `install_graph`); asserting `imageScaling` inside `verify_large` as well is a low-cost improvement.
   - `large_scribble` ([native_test.odin](../native_test.odin#L928)) sets `f.tip[0] = 0xFF` inside the 9-row loop rather than overwriting the full `f.tip` slice before `large_free` (caller ownership isolation is still exercised because `large_free` deletes `f.tip` and pools are drained prior to verification).
   - In `forged_descriptors` ([media_test.odin](../state/media_test.odin#L206-L218)), using pixel slice length `16` (matching `2×2×4`) instead of `8` on the wrapping `praw` cases would isolate pointer-end wrap from length mismatch (`slice_span_ok` itself is already directly tested for wrap and invoked before length checks in `present_cost`).
2. **Worker-pass status headers in `implementation.md` / `tests.md`:**
   - [implementation.md](implementation.md) and [tests.md](tests.md) retain earlier command-restricted worker notes saying the tree was unverified; the authoritative passing verification evidence for this exact revision is .raven/status-media-check.log and `.raven/status-item.e3afguhg/`.

---

## Separate Integration Follow-Up (Tracked, Non-Blocking)

- No external positional `Spec` or `Row` literals exist outside `status_item/` in this checkout; future downstream consumers using full positional literals must rebuild for the appended `images` fields.
- Physical compositor rendering, menu bar space constraints, and tooltip presentation timing are controlled by AppKit and remain outside the representation contract.
- `-build-mode:test` in Odin `dev-2026-12` (previously flagged as an open toolchain question in worker notes) was confirmed supported across all debug and speed native test builds in `.raven/status-item.e3afguhg/`.
