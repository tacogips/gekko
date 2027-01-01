# status_item test evidence

## Popover coverage

| Check | Scope |
| --- | --- |
| Portable state tests | Row styling and height, five display placements, click routing, disabled and unknown primary actions, and overflow on both row policies. |
| Quint simulation and Odin replay | The 36-step popover trace and seeded random traces compare the live revision, panel state, routes and FIFO after every operation. Source controls reject discarding `keep_open` and clearing open state on every update. |
| Unattended AppKit scenarios | Panel styling, seven subview frames and accessibility labels, real target/action dispatch, in-place replacement, Escape, resign-key and detach. Fault injection checks every reached acquisition ordinal across attach and the three update paths. A source control detects a retired button with a live target. Each scenario checks that AppKit windows stay hidden and activation stays unchanged. |
| Gauge consumer | The existing tray host type-checks with the new fields. On-screen interaction with the gauge remains open. |

Run `mise run test:status-item` and `mise run verify:unattended-status-item` for the
corresponding gates. Set `ODIN_CHECK_CONTROLS=1` to run the source controls.
The popover state has simulation and replay evidence. Exhaustive model checking
has no verdict.

## Accepted verification

The coordinator ran all 82 checks successfully on 2026-12-15. Raven checked
126 Lean theorems. Both debug and optimized Odin builds matched 24,207
oracle cases each and passed four native scenarios each. See [review](review.md)
for the final decision. Reproduce with `mise run test:status-item`.
The retry notes below describe earlier stages of the work.

## Update (Retry 8): earlier gate passed (82 commands); new tests unverified

The coordinator gate passed on the previous sources. This turn added, without being able to run anything: a `take`
oracle kind (192 cases, all 16 guard masks), all-16-mask `send` cases, new universal Lean theorems, and `hosted`
assertions for caller-buffer mutation, both clearing orders with `isTemplate == false`, and a non-nil host main
menu fixture. Re-run `mise exec -- python -B status_item/check.py`; the status text below predates the passing run.

## Status (historical): GATE NOT PASSING, NOT RE-RUN

Latest evidence: `.raven/status-item-check.log` (run dir `.raven/status-item.nv1hfcpv`) ended `RESULT FAIL` and `FINAL EXIT STATUS 1`. Only the version probes ran (odin dev-2026-12-nightly:709b1cf, quint 0.35.0, lean 4.36.0). The hygiene check then flagged the word "AppKit" in a comment in `state/state.odin`. `check_hygiene` now strips `//` comments first (`check.py` line 277). A re-run was attempted again in this pass and refused for lack of approval, so nothing past the version probes has ever executed.

Static re-check this pass: the three control anchors in `state.odin` and `Contract.lean` each match exactly once; `@(private = "package")` is on `g_registry` and `g_target_class`; the required test names exist in both test files; the package names (`status_item`, `state`) match the `ODIN_TEST_NAMES` filters; no window/metal/bridge words appear in the facade or example sources. `-define:ODIN_TEST_CLIPBOARD=false` is used nowhere else in the repo and may be an unknown define. It should be harmless, but drop it if Odin objects.

No command below was run by the tester. Every shell command (`mise`, `python3`, `odin`, `quint`, `lean`) needed an approval that was not granted, so there is no `.raven/status-item-check.log` and no pass or fail evidence for any gate. The findings below come from reading the sources only. The coordinator must run the gate before this package is treated as verified.

## Latest pass (Retry 4 review, static only)

Running `mise exec -- python -B status_item/check.py` was attempted again in this pass and refused for lack of approval, so `.raven/status-item-check.log` is unchanged. It still shows the last run (`.raven/status-item.ncmfgipr`): Lean prove, olean and eval passed, and the Odin oracle matched the Lean corpus in debug and speed (11,215 cases each). `deps-facade` failed because `native.odin` did not compile. Nothing after that point has run against this code. That covers the Odin tests, the four native AppKit scenarios, the consumer `--smoke` run, Quint replay and the negative controls.

Read-only check of the Retry 4 fix: the two `dealloc` chains in `native.odin` (lines 381-406) now build an `ObjC.objc_super` and cast `ObjC.objc_msgSendSuper` to a non-variadic `proc "c"`. This matches `gputest/observe.odin:214-219`, which compiles. `observe.odin` assigns `intrinsics.objc_find_class("NSObject")` to an `ObjC.Class` variable without a cast, so the `super_class =` field in `native.odin` should accept it too. This is not compiler-verified. No tests or production code were changed in this pass.

## Earlier pass (Retry 2 review)

`.raven/status-item-check.log` still describes run `.raven/status-item.dt3yr5pp`: `RESULT FAIL`, exit 1, failed at `lean-prove` (`logs/004-lean-prove.log`, `Contract.lean:333`, `updCode_zero_iff`). The implementer's fix (`unfold updCode`, `by_cases h : serial = U64Max`, then case splits and `simp [h]`) was reviewed by reading only. It looks sound: the statement is unchanged, and `simp` should turn `serial == U64Max` into the decidable equality that `h` settles. The gate and `.raven/raven lean prove status_item/Contract.lean` were both attempted again here and refused for lack of approval. The log was not refreshed, so there is no new evidence. Everything after `lean-prove` has never run.

## Reproducible commands

From the repository root, in the foreground (build `.raven/raven` first with `mise run build:raven`):

```
mise exec -- python -B status_item/check.py
```

The result is in `.raven/status-item-check.log`. It lists each child's argv, seed, mode, exit status and full log path under `.raven/status-item.XXXXXXXX/logs/`. On a retry, read that file and the individual logs before editing. The log ends with `FINAL EXIT STATUS 0` only on a pass.

Individual steps the gate runs, for manual reproduction (add `-vet`, `-debug -o:none` or `-o:speed`, and `-out:` under `.raven/`):

- State tests: `odin test status_item/state -vet -define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_INLINE=false`
- Worker rejection: `odin test status_item ... -define:ODIN_TEST_INLINE=false -define:ODIN_TEST_NAMES=status_item.worker_rejection`
- Native scenarios, one process each (`hosted`, `fresh_accessory`, `fault_injection`, `stress_witness`): `odin test status_item ... -define:ODIN_TEST_INLINE=true -define:ODIN_TEST_NAMES=status_item.<name>`
- Consumer: `odin build status_item/example -vet`, then `<binary> --smoke`
- Proofs: `.raven/raven lean prove status_item/Contract.lean`
- Model: `quint typecheck status_item/lifecycle.qnt`, then `quint run --backend rust --invariant safe ... --out-itf`

## Tester changes (tests and gate only; production untouched)

- `state/state_test.odin`: new test `candidate_commit_guards`. It covers two candidates prepared for one vacant slot (the loser must change nothing), a consumed candidate committed twice, an update candidate that outlives a detach, and an out-of-range candidate slot. The existing tests did not exercise the `commit` refusal paths.
- `check.py`: `candidate_commit_guards` added to `REQUIRED_STATE_TESTS`. A new hygiene check fails if `oracle/main.odin` or `replay/main.odin` defines a proc with the name of a production decision. This keeps the oracle and replay calling `state` instead of re-implementing it.

Neither change has been compiled or run. If `candidate_commit_guards` fails, read the failing expectation first. The test is mine, not the implementer's.

## Static review findings (unverified, no execution)

Checked by hand against `state.odin`: the expected values in every existing state test (limits, separators, the 127/128/129 row boundaries, the 16/17 section boundary, serial exhaustion at `max(u64)`, FIFO wrap, send precedence, guard matrix). They agree with the production code. I did not find a contradiction.

Open risks, in rough order of likelihood of a first-run failure:

1. **Raw AppKit selectors and argument types.** Everything in `native.odin` and `status_item.odin` is an `objc_send` with a hand-written selector. Selector spelling, `BOOL` as Odin `bool`, and the `NSEvent otherEventWithType:...` argument types (`Size` for a point, `i16` for the subtype) are checked only by the native scenarios. Expect the first native failure here.
2. **`#+private` on `native.odin` plus `@(private = "package")` globals.** The gate's visibility negatives (`si.g_registry`, `si.g_target_class`) depend on Odin's exact wording. They are matched loosely on "export", "private" or "undeclared". A different diagnostic fails the gate even though the symbol is hidden.
3. **`check_test_log` is text-based.** It needs `Finished N test(s)` and rejects any line matching `skipp`, `leaked`, `FAILED` and similar. A harmless log line containing one of those words fails the gate.
4. **Native scenarios assume a fresh process.** `hosted` asserts `existing_app() == nil` first. Anything in the test runner that creates `NSApp` earlier fails it.
5. **Control anchors.** The negative controls mutate exact source text (`if route.kind != .Action || route.id == 0 {`, the stale-revision guard, the `publish_serial_gt` theorem). They fail closed if the production text changes, which is intended, but a harmless reformat breaks them.
6. **Quint version.** `check.py` requires `0.35.x`, matching `mise.toml`.

## Coverage gaps I could not close

- No independent reference for AppKit behaviour beyond the scenarios themselves. Pixel-byte round trip, `imagePosition`, `isTemplate`, point size, item enabled and state, and `performActionForItemAtIndex:` wiring are asserted in `hosted` only.
- The separator no-edge proof is covered by the Lean-versus-oracle comparison, not by a general induction proof (stated in `implementation.md`).
- The trailing-data ITF negative was dropped by the implementer. The gate has no negative for it.
- `Eval.lean`, `oracle/main.odin`, `replay/main.odin`, `lifecycle.qnt` and `example/main.odin` were not reviewed line by line.
- No input-behaviour test covers real clicks. The package forbids accessibility automation and screen capture, so activation is simulated through `performActionForItemAtIndex:` only.

## Pass criteria for the coordinator

The gate passes only if `.raven/status-item-check.log` ends with `RESULT PASS` and `FINAL EXIT STATUS 0`, shows all four negative controls (`lean-false-theorem`, `oracle-decision-flip`, `itf-post-state`, `stale-token-guard`) in `coverage`, and every child's complete log exists. Any other outcome is a failure. Record the final exit status and log path in the handoff.

## Round 5 (replay dynamic-literals fix)

Gate command (not run this round: `mise exec -- python -B status_item/check.py` was refused approval):

    mise exec -- python -B status_item/check.py   # then read .raven/status-item-check.log

Evidence from the previous run, `.raven/status-item.n0d483v1`, ending `RESULT FAIL` / `FINAL EXIT STATUS 1`:
- Passed: version probes, Lean prove/olean/eval (64 theorems, 26 required), oracle vs Lean corpus in debug and speed (11,215 cases each), `deps-state`, `deps-facade` and `deps-oracle`.
- Failed: `deps-replay`, caused by dynamic map literals in `replay/main.odin`.

Static review of the fix: `status_item/replay/main.odin` now starts with `#+feature dynamic-literals`. I read the whole file and found no further compile problem. It stays leak-clean by design: `g_pairs` keys are freed, the model map is deleted, and the tracking allocator is checked. The first line was the only change.

Still unverified, with no execution evidence: the `replay` build and the Quint directed and random replay; Odin tests in debug and speed with `-vet`; the four native AppKit scenarios; the `--smoke` consumer; all four negative controls. This remains a FAIL until the log shows `RESULT PASS` and `FINAL EXIT STATUS 0`. No production code was changed.

## Round 6 (independent_slots test fix review)

Gate command (not run this round: `mise exec -- python -B status_item/check.py` was refused approval in the tester session as well):

    mise exec -- python -B status_item/check.py   # then read .raven/status-item-check.log

Static review of `state/state_test.odin` `independent_slots` against `state/state.odin` (no execution):
- Reattaching slot 0 gives lifetime = revision = 2 (state.odin:358); slot 1 stays at 1.
- `Token{0, h1.lifetime(1), 2}` mismatches slot 0's lifetime, so Stale is the correct expectation.
- `Token{0, 2, 2}` row 0 matches lifetime and revision, so Accepted and event id 1 is correct. The `send_entered` decision is at state.odin:509.
- The fix is consistent with production. Production was not changed and no invariant was weakened.

Evidence still missing: the edited test itself, speed-mode tests, the four native AppKit scenarios, `--smoke`, the replay build, Quint directed and random replay, and the four negative controls. Status stays FAIL/UNVERIFIED until the log ends `RESULT PASS` / `FINAL EXIT STATUS 0`.

## Round 7 (example smoke script fix review)

Gate command (not run: `mise exec -- python -B status_item/check.py` was refused approval in the tester session):

    mise exec -- python -B status_item/check.py   # then read .raven/status-item-check.log

Evidence from the previous run `.raven/status-item.gi9nio45`: Lean, oracle comparison, dependency closures, debug and speed Odin tests and the native scenarios passed. It failed only at `example-smoke-debug` with `SMOKE check failed: cleared both`.

Static review of `example/main.odin` `smoke` (no execution):
- The command list is TOGGLE, ICON, TITLE, ICON, TITLE, ICON, TITLE, 99. Icon and title start shown and are each toggled three times, so both end cleared. That matches the "cleared both" assertion.
- Check count is 27: 11 before the loop, 8 in the loop, then 8 after it. Update count is 8: 7 handler updates plus `apply` after the rejected update. Both meet the `check.py` thresholds (steps >= 25, updates >= 6).
- The duplicate-id rejection still works because `bad` borrows `a.sec_b`, which the test mutates before `si.update`.
- Production code, `check.py` and the invariants are unchanged.

Evidence still missing: the edited example run in debug and speed, the replay build, Quint directed and random ITF replay, and the four negative controls. Status stays FAIL/UNVERIFIED until the log ends `RESULT PASS` and `FINAL EXIT STATUS 0`.

## Round 8 (lifecycle.qnt `put` rename review)

Gate command (not run: `mise exec -- python -B status_item/check.py` and `quint typecheck` were refused approval in the tester session):

    mise exec -- python -B status_item/check.py   # then read .raven/status-item-check.log

Evidence from the previous run `.raven/status-item.m8pizjlw` (`RESULT FAIL`, `FINAL EXIT STATUS 1`):
- Passed: version probes, Lean prove/olean/eval (64 theorems, 26 required), oracle vs Lean in debug and speed (11,215 cases each), dependency closures, visibility negatives, state/worker/native tests in debug and speed with `-vet` and bad memory fatal, example builds and `--smoke` in debug and speed (`steps=27 failures=0 updates=8`).
- Failed: `quint-typecheck`, `QNT101 Built-in name 'put' is redefined` at `lifecycle.qnt:196` (log `046-quint-typecheck.log`).

Static review (no execution):
- The action is now `emit_op`. It is defined once (line 196) and called 10 times. No `put` remains in `status_item/`.
- I read the whole model for other Quint 0.35 hazards: built-in name clashes, state access inside `pure` definitions, and `nondet` placement. I found none. These are reading checks only, not a typecheck.
- Script lengths agree with the `pc` assertions (capacity 21, rollback 11, routes 15, fifo 74, callback 23, reset 39). Production, proofs and `check.py` are unchanged and no invariant was weakened.

Evidence still missing: `quint typecheck`, Quint directed and random ITF replay against the Odin transitions, the replay build, and the four negative controls. Status stays FAIL/UNVERIFIED until the log ends `RESULT PASS` and `FINAL EXIT STATUS 0`.

## Round 9 (Lean Retry 9 review)

Gate command (not run: `mise exec -- python -B status_item/check.py` was refused approval in the tester session):

    mise exec -- python -B status_item/check.py   # then read .raven/status-item-check.log

Latest log on disk, `.raven/status-item.w4nx12fw`, predates the Retry 9 Lean edits: `RESULT FAIL`, `FINAL EXIT STATUS 1` at `lean-prove` (log `004-lean-prove.log`). Version probes passed (odin dev-2026-12-nightly:709b1cf, quint 0.35.0, lean 4.36.0). Coverage counted by the gate: 13 state tests, 5 native tests, 42 required theorems.

No new execution evidence this round. I changed no tests, `check.py`, production code or invariants. Everything after `lean-prove` in the current tree, including the new `take` oracle cases, the extended `hosted` native test, Quint replay and the negative controls, is unverified. Status stays FAIL/UNVERIFIED until the log ends `RESULT PASS` and `FINAL EXIT STATUS 0`.
