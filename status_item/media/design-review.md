# Status Item Multi-Resolution Media and Long Tooltips — Design Review

## Verdict

**Approved — ready for implementation.**

Independent review of [design.md](design.md) against the baseline contract ([status_item/design.md](../design.md) and [status_item/design-review.md](../design-review.md)), current sources under `status_item/`, repo callers, Odin `dev-2026-12`, macOS AppKit SDK headers, Lean `4.36.0`, Quint `0.35.0`, pinned Raven (`vendor/raven`), and `odin-package-design` found **no blocking defects**. Five specific non-blocking implementation notes are recorded below to prevent subtle traps during implementation and testing.

No implementation or verification has been run yet; runtime checks remain pending implementation.

---

## Independent Verification Performed

1. **Real callers and API compatibility:**
   - Searched all non-`.riela`/non-`.raven` repository files for `status_item`: no external consumers exist outside `status_item/` itself.
   - Inspected [example/main.odin](../example/main.odin), [state/state.odin](../state/state.odin), [state/state_test.odin](../state/state_test.odin), [native.odin](../native.odin), [native_test.odin](../native_test.odin), [oracle/main.odin](../oracle/main.odin), and [replay/main.odin](../replay/main.odin). All `Spec` and `Row` literals use named fields; positional `Icon` literals remain valid because `Icon` is unchanged; `Flat` in `state.odin:250` is properly flagged for named initialization.
   - Checked stack impact of adding `images: Image_Pair` (80 bytes) to `Flat`: `Plan` grows from ~5.1 KiB to ~15.4 KiB, safe on both macOS main-thread and worker-thread stacks.
2. **Arithmetic, budget, and geometry bounds:**
   - Verified required fixture: strip `1533×18×4 + 3066×36×4 = 110,376 + 441,504 = 551,880`; nine actions `9 × (110×18×4 + 220×36×4) = 9 × 39,600 = 356,400`; total `908,280 ≤ 16,777,216`.
   - Verified maxima: single rep max `4096×512×4 = 8,388,608`; max strip pair `2048×256×4 + 4096×512×4 = 10,485,760`; max menu pair `256×256×4 + 512×512×4 = 1,310,720`.
   - Verified budget boundaries: `12 × 1,310,720 + 512×512×4 = 16,777,216` (exact 16 MiB); `10,485,760 + 4 × 1,310,720 = 15,728,640` (pass) vs `+ 5 × 1,310,720 = 17,039,360` (reject); `12 × 1,310,720 = 15,728,640` (pass) vs `13 × 1,310,720 = 17,039,360` (reject).
   - Verified `u32` overflow hazard in existing `icon_length`: `(2^32 - 1)^2 × 4` overflows `u64`, confirming the requirement to bound dimensions before multiplying in `u64`.
3. **Lean proof obligations and IEEE 754 bit encoding:**
   - Verified unsigned IEEE 754 binary64 bit ordering: `[0x3FF0_0000_0000_0000, 0x4020_0000_0000_0000]` is exact for finite `[1.0, 8.0]`, excluding NaNs, infinities, negatives, `-0.0`, `< 1.0`, and `> 8.0`. Exact patterns `0`, `0x3FF0_0000_0000_0000`, and `0x4000_0000_0000_0000` uniquely identify `+0.0`, `1.0`, and `2.0`.
   - Confirmed compatibility with Lean `4.36.0` and `.raven/raven lean prove` / `olean` (`vendor/raven/cli/lean.odin`, `vendor/raven/lean-odin/audit_axioms.py`).
4. **Quint `media` directed scenario and abort mutation control:**
   - Stepped through all 53 transitions of `media` (`9` initial ops + `33` sends + `3` failures + `8` final ops = `53 ≤ 64` budget) against [lifecycle.qnt](../lifecycle.qnt) and [replay/main.odin](../replay/main.odin).
   - Verified that `media` has no successful `update` before step 7 (`prepfail 9`), so mutating `prepare_update` to clear pending events on successful prepare causes the first divergence at step 7 (`media` `prepfail` row) as specified.
5. **Pinned toolchain, AppKit headers, and `check.py` mechanics:**
   - Verified Odin `dev-2026-12` supports `odin build <pkg> -build-mode:test -export-dependencies:json` to cleanly separate 300s compilation from 30s native test execution.
   - Verified macOS AppKit SDK (`NSCell.h`, `NSButton.h`, `NSStatusBarButton.h`, `NSMenuItem.h`): `NSImageScaleNone = 2` (`NSUInteger`) for `setImageScaling:`, nullable strong `image` property on `NSMenuItem`, and `NSStatusBarButton : NSButton`.
   - Verified `scripts/odin_paths.py` honors `ODIN_BUILD_ROOT` so setting `ODIN_BUILD_ROOT` inside the run-local `.raven/status-item.*` directory keeps scratch out of `$HOME` while preserving the `odin_paths.py` resolution rule.
   - Verified `deps.py` writes only to `.raven/deps.*` and cleans up automatically.

---

## Specific Findings (Non-Blocking Implementation Notes)

1. **Resolve oracle corpus encoding vs. forged-slice policy (`design.md` line 87):**
   `design.md` line 87 specifies encoding `pointer presence and signed length magnitude/sign independently` in the revision corpus while also stating `Metadata-only forged slices stay in guarded portable rejection tests`. In Odin, a negative slice length or `(data == nil, len > 0)` cannot be formed without `runtime.Raw_Slice`. Pick one consistent rule in `oracle/main.odin` and `check.py`:
   - **Option A (recommended):** Keep real ~8 MiB+1 backing storage for all non-nil positive lengths in `oracle/main.odin`, and permit `runtime.Raw_Slice` in `oracle/main.odin` strictly for the `len < 0` and `(nil, len > 0)` rejection descriptors (which `state.odin` rejects before dereferencing, with `"base:runtime"` added narrowly to `IMPORTS["status_item/oracle/main.odin"]`), leaving huge unbacked positive-length / pointer-wrap forged slices in `state_test.odin`.
   - **Option B:** Restrict the backed oracle corpus to `len_sign == 0` and `(ptr == 0 ⇒ len == 0)`, reject impossible encodings in `oracle/main.odin`, and cover negative-length / nil-with-positive-length descriptors in `Contract.lean` theorems + `state_test.odin`.
   - Also reject degenerate `(len, text_kind)` corpus pairs (e.g., 4-byte multibyte suffix with `len < 4`, or embedded NUL / incomplete sequence with `len == 0`) in both `Eval.lean` and `oracle/main.odin` so both drivers stay in lockstep.

2. **Attach `.Image` deallocation witnesses inside `NSImage` construction, not after pair completion (`design.md` lines 66–70, 111):**
   In current [native.odin](../native.odin#L606-L612), `attach_witness(g.image, .Image)` is called in `build_graph` only after `make_image` succeeds. With multi-rep `NSImage` construction (`NSImage` allocated before reps 1 and 2) and `media_faults` verifying image witnesses across exhausted rep failures, attach the `.Image` witness immediately after `own(.Image, ...)` inside `NSImage` assembly (for both button and row images), and keep `attach_witness` outside `fault()` so seam count `N` does not change when witnesses are enabled. Otherwise a rep-1 or rep-2 failure increments `g_acquired[.Image]` and `g_released[.Image]` without incrementing `g_dealloc[.Image]`.

3. **Clarify exact-16-MiB budget test cases (`design.md` line 105):**
   `design.md` line 105 writes: *"Twelve maximal menu pairs plus a 512 × 512 legacy icon exactly fill 16 MiB. Reduce legacy width by one for success, append a minimum pair for excess by 20 bytes."* Ensure the test asserts:
   - Exact 16 MiB (`12 × 1,310,720 + 512×512×4 = 16,777,216` bytes) **succeeds** (inclusive limit `cost <= remaining`),
   - Reduced legacy width `511 × 512` (`16,775,168` bytes) **succeeds**, and
   - Appending a minimum `1×1 + 2×2` pair (`+20` bytes) is applied to the **exact-16-MiB** fixture (`16,777,236` bytes, not the reduced-width fixture) to verify +20 byte excess rejection.

4. **Explicit `NSImageScaleNone` type and `icon_length` invalid sentinel (`design.md` lines 44, 68):**
   - In `install_graph`, call `"setImageScaling:"` with `NS.UInteger(2)` (`NSImageScaleNone`, per macOS SDK `NSCell.h`) and assert `"imageScaling"` returns `NS.UInteger(2)` in `media_content`.
   - In `state/state.odin`, have `icon_length(width, height: u32) -> u64` return `max(u64)` (rather than `0`) when dimensions are zero or exceed the maximum allowed extent (`4096 × 512`), because `max(u64)` is strictly unmatchable by any non-negative `int` slice length (`≤ 2^63 - 1`), even under direct calls.

5. **Fault seam granularity, `check.py` process-group supervision, and reviewed metadata (`design.md` lines 111, 117, 121):**
   - In [status_item.odin](../status_item.odin#L65-L78), place a separate fault seam between `systemStatusBar` retention and `statusItemWithLength:` so partial `staged.bar` cleanup without item registration is covered independently from post-registration `button` failure.
   - In [check.py](../check.py#L194), replace `start_new_session=True` (which invokes `setsid()`) with `process_group=0` (Python 3.13 owned process group without a detached session), separate native test compilation (`odin build -build-mode:test`, 300s) from execution (30s), add new `state` decision procedures to `DECISION_PROCS`, add `"base:runtime"` narrowly to `IMPORTS["status_item/state/state_test.odin"]`, and add a distinct media completion witness to `example --smoke` validation.
   - Keep `check.py` writing only run-local `summary.log`/`manifest.json` and atomic `.raven/status-item-check.log`, never touching `.raven/status-media-check.log`.
