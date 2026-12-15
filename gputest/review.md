# gputest Review (Round 2)

## Verdict

**APPROVE** (`approved: true`).

All four blocking findings and all non-blocking hardening items from Round 1 have been repaired and verified against the current sources in a fresh, complete run of `gputest/check.py` (`.raven/gputest-check.log`, evidence directory `.raven/gputest-ytlg1x40/`, `summary.json`: **173/173 checks passed, 0 failures, 0 warnings, `GPUTEST CHECK PASSED`, `exit 0`**). No files outside `gputest/` were modified (`git status --short` shows zero tracked edits).

---

## Resolution of Round 1 Blocking Findings

### 1. Native Metal type and private Darwin/ObjC internals privacy — RESOLVED
- `gputest/types.odin`: `Command.staging` is now an opaque `rawptr` (cast internally by private `staging_buffer` in `command.odin`); `types.odin` no longer imports `vendor:darwin/Metal`; `PIXEL` and `Fault_Plan` are `@(private)`; unused `Command.ended_ok` was removed.
- `gputest/fixture.odin`: `inject` is `@(private)`.
- `gputest/sample.odin`: `MACH_TASK_BASIC_INFO`, `Mach_Time_Value`, `Mach_Task_Basic_Info`, and the `foreign sys_lib` block (`mach_task_self_`, `task_info`) are `@(private = "file")`.
- `gputest/observe.odin`: `objc_disposeClassPair` (`private = "file"` foreign block), `CMD_CLASS_NAME`, and `ENC_CLASS_NAME` (`@(private)`) are private.
- `gputest/check.py` (`check_privacy`) enforces all of the above continuously.

### 2. Gate 3 real-device oracle and public API coverage — RESOLVED
- `gputest/consumer/main.odin` now runs **18 cases (398 expectations, 0 leaks)** under both `MTL_DEBUG_LAYER=1` and `MTL_DEBUG_LAYER=0` in `-o:none` and `-o:speed`, importing only public Gekko packages (`gputest`, `gpu`, `paths`, `text`) with zero native imports or calls:
  - `mixed_observed_pass`: renders 128 quads + 1 prepared `paths` rectangle + 1 `text` sprite in one pass, exercising all 5 observer hooks including `enc_fbytes` and `enc_draw`; verifies exact counts (`1` open/end, `4` vertex uploads / `4192` bytes, `1` fragment upload / `64` bytes, `4` draws, `130` instances), all `11` ordered events, direct-vs-observed pixel parity, interior quad/path/sprite/background pixels, and cross-checks against `emit_quads_counted`, `paths.Path_Stats`, and `text.Sprite_Stats`.
  - `clear_only_and_scale_parity`: verifies clear-only observed-vs-direct-vs-oracle parity (opening one empty pass on both routes) and 1x-vs-2x pixel and count parity.
  - `clear_sync_positive`: verifies positive `clear_sync` on both `.Shared` and `.Private` targets, command/submit/wait balance, unpinning, and preservation across subsequent commands.
  - `gpu_interval`: verifies invalid intervals before wait, valid positive finite increasing interval after wait, and invalid intervals after close and for `nil`.
  - `unobserved_timing`: runs in a dedicated fresh process (`MTL_DEBUG_LAYER=0`) confirming `UNOBSERVED registered=false blocks=0 intervals=20`.
  - `diagnostic_passes`: checks `gpu.color_target`, `gpu.check_overlay` across `.Missing`, `.RGBA`, `.Sample_Only`, `.BGRA`, wrong size, and `nil`, plus `gpu.encode_quads` rejection without opening an encoder.

### 3. Observer/owner bugs and Gate 4 failure/lifetime coverage — RESOLVED
- `gputest/observe.odin`:
  - `enc_end` now reserves ending (`end_reserve`) and marks `p.ended = true` under the same `s.mu` critical section before unlocking to call `real->endEncoding()`.
  - `observe` enforces `cmd_gate` (owner/phase) -> `callback == nil` (`.Bad_Input`) -> `dry_run` eligibility before calling `ensure_classes()`, ensuring rejected requests never register ObjC classes.
- `gputest/fixture.odin` and `gputest/command.odin`:
  - `target` and `diagnostic_pass` check `!rec.live` before following `fixture` links; unbound `Command` in `diagnostic_pass` returns `.Phase`.
  - `configure_descriptor` wraps attachment setup in `NS.scoped_autoreleasepool()`.
  - `clear_sync` loops `wait(&k)` through transient `.Pending` to terminal status before `close(&k)`.
- `gputest/gputest_test.odin` (**29/29 tests passing** in both `-o:none` and `-o:speed` with `ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and `MTL_DEBUG_LAYER=1`):
  - Covers command proxy failure (`fault.proxy = 1`), encoder proxy failure after real open (`fault.proxy = 2`), unended encoder unwind after nested autorelease-pool drain, balanced callback failure after pass one, overlapping open, duplicate `endEncoding`, use-after-end, forwarding target queries (open, off-thread, ended, closed), retained proxy release on a worker thread after fixture teardown (`observer_live_blocks() == 0`), owner/phase precedence over nil callback, true threaded off-thread rejection across all operations, `handle(&k)` in `.Encoding`/`.Sealed` with a real `gpu.on_complete` callback, descriptor reuse across `.Clear`/`.Load`, `gpu_interval` invalid/failed-wait spans, `clear_sync` success and failures, and `diagnostic_pass`/`target` after release and destroy.

### 4. Verification gate (`gputest/check.py`) coverage — RESOLVED
- **Gate 1 (Imports & linkage):** Checks all 15 production packages (`atlas`, `bridge`, `gpu`, `ime`, `layout`, `metal`, `pasteboard`, `paths`, `quad_store`, `shapes`, `surface`, `text`, `ui`, `window`, `images`) via source closure and `deps.py --forbid gputest` (all 15 exit 0, 0 warnings). Builds and links 5 real host probes (`gpu`, `paths`, `text`, `shapes`, `surface`) under `.raven/linkprobe-f9boxahn` confirming package `__TEXT,__text` symbols are linked (11, 35, 10, 5, 5 symbols respectively) with zero `gputest` or observer class references; verifies `consumer-{none,speed}` as positive witness (33 and 22 `gputest` symbols, both observer classes, Metal/Foundation/libobjc); verifies `replay-{none,speed}` links only `/usr/lib/libSystem.B.dylib` with exact `deps.py` set `{gputest/lifecycle, gputest/replay, vendor/raven/quint-odin}`.
- **Gate 2 (Lean & unobserved process):** `.raven/raven lean prove gputest/Readback.lean` passes (`115 declarations, 93 theorems, only propext/Classical.choice/Quot.sound`). Python independently regenerates all `11181` keys and all 15 columns (`['add', 'height', 'invalid', 'ok']`), matching `lean --run gputest/Readback.lean` and `vectors-{none,speed}` row-for-row. Dedicated unobserved process (`MTL_DEBUG_LAYER=0`) verifies `UNOBSERVED registered=false blocks=0 intervals=20`.
- **Gate 5 (Rust Quint & ITF):** `quint check`, `quint test --backend rust --seed 47 --max-samples 1` (8 directed tests including an `imb=true` witness in `observedUnwindTest.itf.json`), `quint run --backend rust` (100 traces of length 51 covering all 24 ops), and `.raven/raven quint simulate ... safe 100 50 47` (100 traces copied into `.raven/gputest-ytlg1x40/quint/simulate/`) all pass and replay cleanly with 0 leaks in both `-o:none` and `-o:speed`.
- **Gate 6 (Controls):** Baseline SHA-256 hashes recorded and re-verified unchanged across both `-o:none` and `-o:speed`. All 5 source-mutation controls compiled cleanly and exited 2 with exact expected diagnostics, and all unmodified-binary expectation-mutation (exit 2) and decode-rejection (exit 3) controls for `replay --itf`, `vectors --expect`, and `consumer --expect` passed with exact diagnostics and clean untouched re-runs (exit 0) in both modes.

---

## Verification Evidence Audited

- Combined gate log: `.raven/gputest-check.log` (timestamp `2026-12-15 21:22:39`, newer than all files under `gputest/`).
- Evidence directory: `.raven/gputest-ytlg1x40/` (`summary.json`, 173 checks, 0 failures, 0 warnings).
- Toolchain versions: Odin `dev-2026-12-nightly:709b1cf`, Lean `4.36.0`, Quint `0.35.0`, local `.raven/raven`.
- Proof/model coverage boundary:
  - Lean proves exact integer readback guard decisions, bounds, 256-byte alignment, row/pixel containment, and compaction indexing (`Readback.lean`); differential vectors bind Lean == Python == Odin (`vectors`), while Metal copy/driver behavior is verified directly on device.
  - Quint and ITF replay establish lifecycle correspondence for the 8 directed and 100 random traces over the shared `gputest/lifecycle` transition function; native resource/observer behavior is paired with in-package and consumer GPU tests.
  - Physical multi-device mismatch is not exercised on this single-GPU host and is covered via the private `device_mixup` predicate seam.

---

## Non-Blocking Notes (Informational)

1. `gputest/implementation.md` and `gputest/tests.md` still carry the pre-verify worker handoff note indicating commands were not run in the worker shell; `.raven/gputest-check.log` and `.raven/gputest-ytlg1x40/summary.json` are the authoritative passing verification logs.
2. In `gputest/command.odin:267-268` (`diagnostic_pass`), `!d.rec.live` is checked before `owner_bad(d.self, d, d.thread)`, so a copied or off-thread already-released `Diagnostic_Pass` returns `.Phase` instead of `.Owner` (safe, no dereference or mutation).
3. In `gputest/check.py` (`decide`), the arbitrary-precision Python oracle is mathematically exact over all 11,181 rows; using `4 * w + 255 > limit` and `h * stride > limit` directly would further decouple it from the division form in Lean/Odin.
