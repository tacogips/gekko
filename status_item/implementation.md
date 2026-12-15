# Status item implementation record

## Accepted verification

The coordinator ran all 82 checks successfully on 2026-12-15. Raven checked
126 Lean theorems. Both debug and optimized Odin builds matched 24,207
oracle cases each and passed four native scenarios each. See [review](review.md)
for the final decision. Reproduce with `mise run test:status-item`.
The retry notes below describe earlier stages of the work.

Implements `status_item/design.md` (approved in `design-review.md`). Everything lives in
`status_item/`. No git writes, no other package touched, no new dependency.

## Retry 9 (Lean repair after gate failure at `lean-prove`, UNVERIFIED by this worker)

The gate (`.raven/status-item.w4nx12fw`) stopped at command 004 (`lean-prove`, exit 1), so nothing after the
proofs ran on the retry-8 sources. Errors in `.raven/status-item.w4nx12fw/logs/004-lean-prove.log` and the repair:

1. `if_pos`/`if_neg` are deprecated (error) in this Lean. Added local `ite_t`/`ite_f` (proved by `simp [h]`) before
   `rowOk_spec` and used them in `rowOk_spec`, `sectionOk_spec` and `normalize_facts`.
2. `goRows_spec`: `subst hs'` on `s' = seen` eliminated `seen`; replaced by `rw [hs'] at h2`.
3. `sectionOk_spec`: `by_contra` is not core; `hle` is now `Nat.not_lt.mp (fun hlt => hc (by simp [hlt]))`.
4. `good_join`: removed the unused simp argument `hE` (the linter is an error).

Shell access to `.raven/raven`, `lean`, `odin`, `python3` and `sed` needed approval again, so these edits were **not
compiled**. Statements and `REQUIRED_THEOREMS` are unchanged; if a proof still fails, fix the named lemma from the
log. The coordinator must re-run `mise exec -- python -B status_item/check.py` and read
`.raven/status-item-check.log`. Everything from the oracle `take` case, `native_test.odin` and `native.odin`
changes of retry 8 is likewise still unrun.

## Retry 8 (review round: three blocking gaps repaired, UNVERIFIED by this worker)

The previous coordinator gate run (82 commands) passed on the older sources. This turn repaired the three
blocking findings of `review.md` using file tools only; `lean`, `odin`, `mise` and `python3` again required
approval, so **none of the changes below was compiled, proved or run**. The coordinator must re-run
`mise exec -- python -B status_item/check.py` and read `.raven/status-item-check.log`.

1. **Universal Lean theorems** (`Contract.lean`). New, no `sorry`/axiom:
   `choose_exhausted_none`, `chooseCode_exhausted` (universal code 4), `icon_offset_bounded`,
   `normalize_no_leading_sep`, `normalize_no_trailing_sep`, `normalize_no_consecutive_sep`,
   `normalize_length_le`, `normalize_ids_unique_nonzero`, `normalize_row_kinds` (via `Good`, `endSep`,
   `actionIds`, `Fresh`, `goRows_spec`, `sectionOk_spec`, `allOk_spec`), and route membership
   (`Cfg`, `Inv`, `inv_publish`, `inv_detach`, `inv_pop`, `send_step_inv`, `inv_send`). `rowOk` was restated with
   Prop conditions and appends to `seen` (same decisions; Eval/oracle compare it with production), which makes
   the proofs simple. All are registered in `REQUIRED_THEOREMS`. If any proof fails to elaborate, fix the
   named lemma; the statements are what matter.
2. **take_overflow differential** . `takeSlot` (busy guard, valid handle, slot) replaces `takeStep`. `Eval.lean`,
   `oracle/main.odin` (`do_take`: `st.enter(.Observe)` then `st.take_overflow`; `code_of` now maps `Busy` to 6) and
   `check.py` add the `take` kind: 16 guard masks x valid/invalid x 0/5/32 queued x both bits (192 cases) with
   coverage checks for Ok, Invalid_Handle and Busy and for returned/cleared bits. `send` now crosses all 16 masks.
3. **Native test** (`native_test.odin`, `hosted`): a non-nil transient `NSMenu` host `mainMenu` is installed and
   restored; caller strings, row and pixel buffers are scribbled after attach and after update and the native
   `NSButton`, `NSMenuItem`, `NSBitmapImageRep` and delivered action id are re-read; both clearing orders
   (both -> image only -> neither, both -> title only -> neither) assert `imagePosition` for all four states, and
   `isTemplate == false` for a non-template icon.
4. Non-blocking: `native.odin` dealloc hooks restore a default context; the stride check is overflow-safe.

Deviations 4 and 5 below are therefore **resolved**; the rest of the file is the earlier record.

## Verification status of the earlier worker turn: nothing had been executed

This worker had no shell access to `odin`, `mise`, `quint`, `lean`, `python3` or `.raven/raven`
(every such invocation required approval and none was granted). All files were written with the
file tools only and were **never compiled, proved, simulated or run**. There is no
`.raven/status-item-check.log`. The coordinator must run, from the repository root:

    mise exec -- python -B status_item/check.py

and read `.raven/status-item-check.log` plus the individual logs it lists. Expect first-run
failures: compile errors in Odin (the AppKit sends are untested), proof failures in Lean (tactics
were chosen by reading, not by running), and possibly Quint syntax errors. Each gate prints the
failing child and its log path. Unchecked, by name: `odin` builds and tests (state, facade,
oracle, replay, example), `.raven/raven lean prove/olean`, `lean --run`, `quint typecheck/run`,
`otool -L`, `deps.py`, and `check.py` itself (also never byte-compiled).

## Retry 1: `.raven/status-item-check.log` (exit 1)

A gate run exists. Its version probes passed (odin dev-2026-12-nightly:709b1cf, quint 0.35.0, lean 4.36.0). It then
stopped with `RESULT FAIL: status_item/state/state.odin: headless code must not reach AppKit...`. Cause: the
hygiene regex matched the word "AppKit" in the header comment of `state/state.odin` (line 5), not an import. Fix:
`check_hygiene` in `check.py` now strips `//` comments before searching for `vendor:darwin|sys/darwin|AppKit|foreign
import`. Production code is unchanged; the import allow-list still applies to real imports. I re-read `IMPORTS`
against every `import` line in the package and they match.

I could not re-run the gate: every `mise`, `python3` and `odin` command needs an approval that this worker does not
have. So the gate has still only passed its three version probes, and no later gate (builds, tests, proofs,
oracle, replay, controls) has produced evidence. The coordinator must run
`mise exec -- python -B status_item/check.py`, then read `.raven/status-item-check.log` and the per-child logs.

## Retry 2: `.raven/status-item-check.log` (exit 1, run dir `.raven/status-item.dt3yr5pp`)

The hygiene fix worked: the gate passed the version probes and reached `lean-prove`
(`logs/004-lean-prove.log`). Lean reported exactly one error, `Contract.lean:333:90`, an unsolved goal
`¬(if serial = U64Max then 4 else 2) = 0` in `updCode_zero_iff` (the `valid=true, specOk=false` case, where
`simp` could not decide the `serial == U64Max` branch). Every other theorem in the file elaborated.
Fix: the proof now does `unfold updCode`, then `by_cases h : serial = U64Max` before the Boolean case splits and
`simp [h]`. The statement is unchanged, so no theorem was weakened and the 26-theorem requirement is unaffected.

I could not re-run `.raven/raven lean prove` or the gate: both need an approval this worker does not have.
So the fix is **unchecked**, and the gates after `lean-prove` (Eval comparison, builds, tests, native scenarios,
smoke, Quint replay, negative controls) have still never run. The coordinator must run
`mise exec -- python -B status_item/check.py` and read `.raven/status-item-check.log` plus the per-child logs.
Expect further first-run failures in the later gates.

## Layout

| File | Role |
| --- | --- |
| `state/state.odin` | Portable decisions (package `state`, `core:unicode/utf8` only): types, validation, 16-slot registry, serials, FIFO, guards, send decision, prepare/commit/abort |
| `status_item.odin` | Public facade: aliases, attach/update/detach/poll/take_overflow/dispatch_one, begin_accessory, pump_once |
| `native.odin` | `#+private`: AppKit graphs, counted acquisitions, fault injection, target class, images, menus |
| `state/state_test.odin`, `native_test.odin` | Headless and native tests |
| `Contract.lean`, `Eval.lean` | Independent Lean model, theorems, executable oracle |
| `oracle/`, `replay/`, `example/` | Production-decision oracle, ITF replay, external consumer with `--smoke` |
| `lifecycle.qnt` | Quint model, six directed scenarios and a random step |
| `check.py` | Acceptance gate |

## Decisions

- **Raw typed sends, not the AppKit bindings.** The vendor `AK.StatusItem`/`StatusBar` bindings were not
  readable in this environment, so every AppKit and Foundation call is an `intrinsics.objc_send` with an
  explicit selector. This removes dependence on binding names but means selector spelling and argument
  types are unverified. AppKit is linked through a private `foreign import` anchored on
  `NSApplicationMain`.
- **Constants as strings.** `NSCalibratedRGBColorSpace` and `NSDefaultRunLoopMode` are built from their
  documented string values (`"NSCalibratedRGBColorSpace"`, `"kCFRunLoopDefaultMode"`) instead of reading
  the framework globals. `NSApp` is read with `dlsym(RTLD_DEFAULT, "NSApp")` so "no application" never
  creates one.
- **State owns every decision.** `send_entered`/`send` take the native identity resolution as two inputs
  (`receiver_ok`, `row`); the facade resolves them by exact pointer identity in the retained row table and
  never messages the sender. Prepare mutates nothing; `abort` is therefore a no-op on the registry and
  injected preparation failure is modelled by aborting a real prepared candidate.
- **Commit order.** Native objects are built off the live graph, the item is acquired last, the state is
  committed, then void setters install the fields and the old revision is disconnected and released.
  A commit that unexpectedly refuses (it cannot, under the guard) tears the staged graph down.
- **Guard matrix** is `state.busy`: mutation and observe refuse on mutation|action; dispatch adds dispatch;
  pump adds pump; a native action refuses on mutation|action. `dispatch_one` keeps only the dispatch guard
  across the callback so the callback can poll, update, detach and attach.
- **Fault injection and counters** (`g_fault_at`, `g_acquired/g_released`, `g_status_registered/removed`,
  `g_dealloc`) are package-private seams used only by `native_test.odin`. Witness objects are associated
  with menus and images only when `g_witness_on` is set.
- **Native tests use `testing.expect*`** with structured early returns and a deferred `fx_cleanup`, never
  `fail_now`, so transient status items are removed on every exit (review note 1). `dealloc` chaining uses a
  non-variadic `objc_msgSendSuper` binding (note 2). The creating `NSStatusBar` is retained with the item
  and used for `removeStatusItem:` (note 3).
- **Quint model abstraction.** Serial exhaustion is not modelled (it would need 2^64 integers); it is covered
  by `state_test.odin` and the oracle corpus. Native identity is the `recv`/`tm`/`row` input of a send.
  Result codes are documented in the model header.
- **Event pump.** `begin_accessory` creates the shared application with the accessory policy and calls
  `finishLaunching` once; it installs no delegate and never activates. `pump_once` is only for the application
  it created, validates ownership, running state and timeout in that order (`pump_preflight`, testable with a
  fixture), then does one bounded `nextEventMatchingMask` turn.

## Known deviations from the design (for the reviewer)

1. **Native scenario timeout.** `odin test` compiles and runs in one command, so the per-scenario child
   timeout is 300 s (compile included), not 30 s. A separate 30 s run bound would need the test binary built
   first, which `odin test` does not expose here.
2. **Visibility negative control** checks the compiler diagnostic for the symbol name and a
   visibility-flavoured message; the exact Odin wording was not available to confirm.
3. **Trailing-data ITF variant** was dropped from the replay negatives because the pinned JSON parser may
   accept trailing text; truncation, unknown/missing/extra columns, wrong results and bad arguments remain.
4. **Separator normalization theorems** cover empty sections, consecutive/leading and trailing separators and
   zero sections. A general "joined output has no edge separator" induction proof is not provided; the join is
   compared exhaustively (up to three rows, and two sections of up to two rows) by the Lean/oracle comparison.
5. **Hosted scenario** does not install a main menu on the host fixture; it records the host's existing
   (possibly nil) main menu, delegate, policy, running and active state and requires them unchanged.

## Evidence still missing

Everything in `check.py`: Lean axiom audit and theorem count, Lean-versus-production comparison (about 11k
cases in debug and speed), dependency closures, `-vet` builds, memory-tracked tests in both modes, the four
native scenarios, `--smoke`, 6 directed and 100 random ITF traces with replay, and the four negative controls
(false theorem, flipped production decision, corrupted ITF post-state, disabled stale revision guard).
Nothing here should be read as passed.

## Retry 4 (after `.raven/status-item-check.log`, run `status-item.ncmfgipr`)

That run passed Lean prove/olean/eval, oracle debug/speed comparison (11215 cases each) and the `state`
closure, then failed at `deps-facade` (log `.raven/status-item.ncmfgipr/logs/015-deps-facade.log`) with three
compile errors in `native.odin`. Repairs:

- **Redeclared foreign `objc_msgSendSuper`**: removed the local foreign binding and local `Super` struct (they
  clashed with the one in `core:sys/darwin/ObjectiveC`). `dealloc` chaining now builds `ObjC.objc_super` and
  casts `ObjC.objc_msgSendSuper` to a non-variadic `proc "c" (^ObjC.objc_super, ObjC.SEL)`, the same pattern as
  `gputest/observe.odin`, as the design review requested.
- **`transmute` on pointer-like values** (two sites in `build_class`) replaced with `rawptr(...)` casts.

### Not verified in this retry
The shell here refused `odin check`, `python`, and `mise exec -- python -B status_item/check.py` (approval
required), so none of these edits was compiled. The `ObjC.objc_super` field types (`receiver`, `super_class`)
are copied from `gputest/observe.odin`; `super_class` is assigned the `NS.Class`-typed result of
`objc_find_class`, which may need a cast if the compiler disagrees. The coordinator must rerun
`mise exec -- python -B status_item/check.py` and read the new `.raven/status-item-check.log`; checks after
`deps-facade` (tests, native scenarios, replay, controls) have not yet run against this tree.

## Retry 5 (after `.raven/status-item-check.log`, run `status-item.n0d483v1`)

That run passed Lean prove/olean/eval (64 theorems), oracle debug/speed (11215 cases each), `deps-state`, `deps-facade` and `deps-oracle`. It failed at `deps-replay` (log `.raven/status-item.n0d483v1/logs/017-deps-replay.log`): `replay/main.odin:503` used a dynamic map literal for `actions` without the feature flag. Fix: added `#+feature dynamic-literals` as the first line of `replay/main.odin` (same as `window/replay/main.odin`). No production code changed.

### Not verified in this retry
The shell here refused `odin check`, `mise exec -- python -B status_item/check.py` (approval required). The edit is uncompiled, and later gates have not run: replay build, Odin tests (debug/speed), native scenarios, `--smoke`, Quint replay, negative controls. The coordinator must rerun `mise exec -- python -B status_item/check.py` and read `.raven/status-item-check.log` and the per-child logs.

## Retry 6 (after `.raven/status-item-check.log`, run `status-item.m38xy8tg`)

That run passed Lean prove/olean/eval (64 theorems), oracle debug/speed (11215 cases each), all dependency closures, `-vet` package builds, the reverse-dependency builds and the negative-control visibility checks. It failed at `test-state-debug` (log `.raven/status-item.m38xy8tg/logs/028-test-state-debug.log`): `state.independent_slots` expected `Token{0, h1.lifetime, 1}` to be Stale but got Accepted.

Cause: a test bug, not a production bug. Lifetimes are per-slot serials (design: "per-slot monotonically increasing u64 serial"), so two fresh slots both have lifetime 1 and revision 1, and the token was a valid token for slot 0. Fix (test only): detach and reattach slot 0 first so its lifetime is 2, then require the cross-slot token with slot 1's lifetime to be Stale, and the correct slot 0 token to be Accepted and delivered. Production `state.odin` is unchanged, so the oracle/Lean evidence from that run still applies.

### Not verified in this retry
The shell refused `mise exec -- python -B status_item/check.py` and `odin test` (approval required). The test edit is uncompiled. Checks after `test-state-debug` have not run: speed tests, the four native scenarios, `--smoke`, replay build, Quint directed/random replay and the negative controls. The coordinator must rerun `mise exec -- python -B status_item/check.py` and read `.raven/status-item-check.log` and the per-child logs.

## Retry 7 (after `.raven/status-item-check.log`, run `status-item.gi9nio45`)

That run passed everything through the debug and speed native scenarios and the example build. It failed only at `example-smoke-debug` (`.raven/status-item.gi9nio45/logs/042-example-smoke-debug.log`): `SMOKE check failed: cleared both`.

Cause: a bug in the example's scripted path, not in the library. The historical command list toggled icon and title twice each, so both ended shown while the script asserted both cleared. Fix: the list is now TOGGLE, ICON, TITLE, ICON, TITLE, ICON, TITLE, 99, so icon and title are each toggled three times and end cleared. That gives 27 steps and 8 updates, so the `check.py` thresholds (at least 25 steps, at least 6 updates) are unchanged. No library, proof, model or `check.py` change was made, so the earlier evidence from that run still applies.

### Not verified in this retry
`mise exec -- python -B status_item/check.py` was refused in this shell (approval required), so the edit is uncompiled. The release-mode smoke, replay build, Quint directed and random replay, and the four negative controls have not run on this tree. The coordinator must rerun `mise exec -- python -B status_item/check.py` and read `.raven/status-item-check.log`.

## Retry 8 (after `.raven/status-item-check.log`, run `status-item.m8pizjlw`)

That run passed every gate through the speed native scenarios, both example builds and both `--smoke` runs (27 steps, 8 updates), and the oracle (11215 cases compared in debug and speed). It failed only at `quint-typecheck` (`.raven/status-item.m8pizjlw/logs/046-quint-typecheck.log`): `QNT101 Built-in name 'put' is redefined in module 'lifecycle'` at `lifecycle.qnt:196`.

Fix: the action `put` is renamed `emit_op` at its definition and at all 10 call sites in `lifecycle.qnt`. A grep confirmed there are no other `put(` substrings. The name appears in no ITF field, in `check.py` or in `replay/main.odin`, so the replay contract (`op`, `a`, `b`, `c` and the columns) is unchanged. No production, proof or `check.py` change.

I also read the rest of the model for other Quint 0.35 typecheck hazards (reserved words, `val` or `pure val` state access, record spread, lambda shadowing of state variables) and found none. That is a read-only check, not a typecheck.

### Not verified in this retry
`quint typecheck` and `mise exec -- python -B status_item/check.py` were refused in this shell (approval required). The rename is unchecked by the compiler. The Quint directed and random replay and the four negative controls have never run on any tree. The coordinator must rerun `mise exec -- python -B status_item/check.py` and read `.raven/status-item-check.log`.
