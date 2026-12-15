# macOS Status Items Design Review

## Verdict

**Approved — ready for implementation.**

The revised `status_item/design.md` resolves all five blocking findings from the first review and satisfies parity, feasibility, bounds, ownership, concurrency, proof-correspondence, Quint replay, and acceptance-gate requirements against Odin `dev-2026-12`, macOS AppKit/Foundation bindings, `window/` reference patterns, `odin-package-design`, and pinned Raven (`vendor/raven`).

No implementation, Lean proof, Quint replay, or `.raven/status-item-check.log` exists yet; verification remains pending implementation.

---

## Resolution Audit of Prior Blocking Findings

| # | Prior Finding | Resolution in `status_item/design.md` | Status |
| --- | --- | --- | --- |
| 1 | Visibility vs main-thread native test seams | Package-private seams (`@(private = "package")`, verified via negative external compilation of `si.g_registry` and `si.g_target_class`) stay inside `status_item`. Worker-thread `odin test` (`-define:ODIN_TEST_INLINE=false`) covers `status_item/state` and `status_item.worker_rejection`; per-scenario main-thread processes (`-define:ODIN_TEST_INLINE=true -define:ODIN_TEST_NAMES=status_item.<scenario>`) assert `pthread_main_np() == 1` for `hosted`, `fresh_accessory`, `fault_injection`, and `stress_witness`; external `status_item/example --smoke` exercises strictly the public API (lines 13, 65, 148–150). | Resolved |
| 2 | `NSString` borrowing trap & AppKit ownership gaps | Explicitly forbids `initWithOdinString`; mandates `initWithBytes` / `init` with separate alloc/init checks and an owned non-nil empty `NSString` for menu title, `keyEquivalent`, and empty button title. Specifies uniform `+1` ownership for both action items and retained `AK.MenuItem.separatorItem()`, full `NSBitmapImageRep` layout/stride/point-size/release checks (`AK.CalibratedRGBColorSpace`, nonpremultiplied alpha-last RGBA8), helper-based acquire/release and registration counters (never `retainCount`), `objc_msgSendSuper` `dealloc` chaining + `objc_setAssociatedObject` witnesses, `pthread_main_np() == 1` preflight, `object_getClass(self) == g_target_class`, and zero messages to `sender` (lines 69, 85, 89–92, 96–99). | Resolved |
| 3 | Underspecified API, precedence, and edge cases | Defines full public types, signatures, and total left-to-right error precedence for all 8 operations plus internal send-outcome precedence and the 4-guard reentrancy matrix (`mutation`, `dispatch`, `pump`, `action`) on caller-owned `state.Registry`. Clarifies sticky overflow clearing/preservation, zero sections (`setMenu(nil)`), all four `AK.CellImagePosition` states (`.Left`, `.Only`, `.NoImage`, `.NoImage`), strict icon absence (including `-0.0` via bit check and non-nil empty `raw_data`), lowest-vacant non-exhausted slot selection (`Capacity` vs `Serial_Exhausted`), per-section separator validation, and `pump_once` deadline/mask rules (lines 19–63, 69–85, 105–107). | Resolved |
| 4 | Quint API mismatch, directed budgets & package paths | Replaces duplicate-slot attach with 16-slot `capacity` exhaustion and lowest-vacant reuse. Assigns sufficient per-scenario step budgets (`24`, `32`, `32`, `100`, `40`, `48`) and `--observation <scenario>Done` terminal witnesses (confirmed supported on pinned Quint `0.35.0` with `--backend rust --out-itf`, exiting `0` and emitting ITF on match and exiting `1` on miss). Names all five packages (`status_item/state`, `status_item`, `status_item/replay`, `status_item/oracle`, `status_item/example`) and specifies exact-parent-path checks so headless closures exclude the facade without excluding `status_item/state` (lines 127–142, 148). | Resolved |
| 5 | Lean isolation, check summary log & control #4 staging | Separates pure `status_item/Contract.lean` from `IO` `status_item/Eval.lean` using fresh absolute `RAVEN_LEAN_OLEAN=<run_dir>/olean`, `.raven/raven lean prove`, `.raven/raven lean olean`, and `LEAN_PATH=<run_dir>/olean lean --run`. Adds Lean obligations for `U64_MAX` exhaustion, invalid-send overflow preservation, `take_overflow`, and separator normalization. Specifies `<run_dir>/summary.log` + atomic `.raven/status-item-check.log`, per-child foreground timeouts (`30s` native / `300s` other), isolated control #4 staging with `-export-dependencies:json` canonical path and source-digest checks, `-vet` + bad-memory-fatal test flags in debug and speed, `mem.Tracking_Allocator` in standalone binaries, and `!bool(nsapp->isActive())` focus verification (lines 111–123, 146–152). | Resolved |

---

## Feasibility Checks Performed Against Repo & Toolchain

- **Odin `dev-2026-12` bindings:** Verified `AK.StatusBar`, `AK.StatusItem`, `AK.StatusBarButton`, `AK.Button` (`title`/`setTitle`/`image`/`setImage`/`imagePosition`/`setImagePosition`), `AK.View` (`toolTip`/`setToolTip`), `AK.CellImagePosition` (`.NoImage`, `.Only`, `.Left`), `AK.VariableStatusItemLength`, `AK.Menu` (`setAutoenablesItems`, `performActionForItemAtIndex`), `AK.MenuItem` (`separatorItem`, `initWithTitle`, `setTarget`, `setAction`, `setEnabled`, `setState`), `AK.BitmapImageRep` (`initWithBitmapDataPlanes...bitmapFormat...`, `bitmapData`, `isPlanar`, `samplesPerPixel`, `bitsPerPixel`, `bytesPerRow`, `bytesPerPlane`, `bitmapFormat`), `AK.BitmapFormatFlag.AlphaNonpremultiplied`, `AK.CalibratedRGBColorSpace`, `AK.Application` (`App`/`NSApp`, `isRunning`, `isActive`, `finishLaunching`, `setActivationPolicy`, `nextEventMatchingMask`, `sendEvent`, `updateWindows`), `NS.String` (`init`, `initWithBytes`), `NS.Date` (`distantPast`, `dateWithTimeIntervalSinceNow`), `NS.DefaultRunLoopMode`, and `ObjC` (`objc_super`, `objc_msgSendSuper`, `objc_setAssociatedObject`).
- **Odin test runner:** Verified `ODIN_TEST_INLINE`, `ODIN_TEST_NAMES`, `ODIN_TEST_TRACK_MEMORY`, `ODIN_TEST_FAIL_ON_BAD_MEMORY`, and `ODIN_TEST_CLIPBOARD` in `core/testing/testing.odin` and `core/testing/runner.odin`.
- **Raven CLI & Quint `0.35.0`:** Verified `vendor/raven/cli/lean.odin` (`prove` and `olean` with `RAVEN_LEAN_OLEAN`) and `quint run --backend rust --observation ... --out-itf ...` exit-code and ITF-emission semantics.

---

## Non-Blocking Implementation Notes

1. **Avoid `testing.fail_now` before cleanup under `ODIN_TEST_INLINE=true`:** In Odin `dev-2026-12` (`core/testing/testing.odin`), `testing.fail_now` and panics call `runtime.trap()` immediately when `INLINE` is true, bypassing `defer` and `testing.cleanup`. Native main-thread scenarios should use `testing.expect*` with structured early returns so `defer` always detaches and removes transient status items before reporting failure or exiting.
2. **Non-variadic `objc_msgSendSuper` binding for `dealloc`:** Declare a non-variadic `proc "c" (super: ^ObjC.objc_super, op: NS.SEL)` foreign binding for `objc_msgSendSuper` when chaining `dealloc` to `NSObject`, ensuring exact C ABI compliance on arm64/x86_64.
3. **Retain the creating `NSStatusBar` reference:** Retain (or verify) the creating `AK.StatusBar` pointer alongside the retained `AK.StatusItem` so `removeStatusItem:` always targets the creating bar cleanly on detach and partial-attach unwind.
