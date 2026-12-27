# Resident window lifecycle: independent test report

## Status (Pass 7, latest): gate passed in a coordinator run; one later fix is unexecuted

I could not run anything this pass: every command that runs a tool needed approval that was not granted.
Only reading worked, so I produced no new exit status or log. The evidence below comes from the coordinator's
last run, `.raven/resident-window-check.log` (run dir `.raven/resident-window.kmw0sffv`).

**Executed by the coordinator (cited, not re-run by me):**
- `mise exec -- python -B tests/resident_window/check.py`: `RESULT PASS`, exit 0. Coverage line: 172 Lean theorems
  (46 required), 14 directed and 80 random Quint traces (seeds 20261216 and 20261217), 2491 rows compared for
  Lean vs Quint and for production debug and speed, and consumer scenarios in debug and speed.
- Every negative control reported the column or error it was meant to hit: `done-absorbing`, `done-reentry`,
  `outstanding-retire`, `stale-native` and `override-refusal` diverged in `ph`, `itf` in `fx`, the consumer-leak
  control reported a memory error, and the milestone and attempt controls rejected the mutation.
- The 12 visibility probes (including `resident_backend`, `res_step`, `Driver`, `g_run_active`) all failed to build, as required.
- `mise run verify:packages` then failed with `test source in production window/resident_test.odin`.

**Unexecuted since that run:**
- `#+test` was added as line 1 of `window/resident_test.odin` (Retry 7). I confirmed by `grep -L` that every
  `*_test.odin` under `window/` and `tests/resident_window/` now starts with `#+test`. That only shows the tag is present.
- `verify:packages` and `test:window` have not been re-run since that edit, and the file now compiles only under `odin test`.
  The consumer, `check.py` and `test:status-item` were also not re-run after it.
  Because only a test-only file's tag changed, the gate result is unlikely to change, but this is not confirmed.

**Correction:** the earlier Pass 6 note below claimed the `@(private)` fix was missing. That was wrong.
`window/backend.odin:1` has a file-level `#+private`, which makes `resident_backend` package-private. The
`negative-resident_backend` probe passed in the recorded run. The older sections below are kept as history and
describe states before the passing run.

## Pass 6 (latest tester turn): static review only, nothing executed. Defect found.

`mise exec -- python -B tests/resident_window/check.py` and `python3 -B scripts/odin_paths.py` were refused ("requires approval").
Only `grep`, `ls` and `sed` ran, so there is no new exit status, log or seed.

- **Retry 6 fix is missing from this tree.** `implementation.md` ("Retry 6") says `window/backend.odin` marks
  `resident_backend` `@(private)`. In this tree, `window/backend.odin:44` reads `resident_backend := Backend {` with no
  attribute. The only `@(private...)` hits in `window/` are `backend.odin:69` (an unrelated `file`-private foreign block) and
  the `*_test.odin` files. The fix was either never applied here or was lost.
- **Consequence:** `negative-resident_backend` in `check.py:807` (`_ = &win.resident_backend`) will still build with exit 0.
  The gate will fail with "exit 0 (expected failure)", exactly as in the last recorded run.
- **Fix for the implementer (I did not edit production):** put `@(private)` on the line above
  `resident_backend := Backend {`. The only user is `window/resident.odin:67,71`, which is in the same package.
  The `_test.odin` files do not reference it.
- **Probe review:** the probe keeps the `symbol in diagnostic` and `export|private|undeclared|not declared` checks, so a build
  failing for another reason would not pass. The other probes (`res_step`, `Driver`, `resident_test_step`, `g_run_active`,
  `appkit_backend`, `existing_app`, `ak_*`, `gpu_completed`) have never run in a recorded gate. I did not check whether each is
  already private.
- **Still never executed:** the remaining visibility probes, the milestone controls, the consumer-leak control and the final
  pinned-source check.

## Pass 5: static review only, nothing executed

Read-only commands ran. `python3 -B -I -c ...` (syntax check), and every other command that runs an interpreter or
tool, was refused with "requires approval". `odin`, `mise`, `lean`, `quint` and `.raven/raven` are installed, so only
approval is missing. No gate, proof or native run happened, so there is no new exit status or log.

- **Retry 5 `done-absorbing` mutation reviewed (`check.py:831`, `window/resident_driver.odin:280`).** The old anchor
  (`if s.quit {` through `s.ph = .Idle`, three-tab indent) occurs exactly once in `resident_driver.odin`, and `mutate`
  also enforces a single occurrence at run time. The replacement `if false {` makes a latched quit return to Idle after
  `Ended`. By reading, the first divergent column from the Lean oracle should be `ph`, then `fx`, `quit` and `ended`
  afterwards. That matches the allowed set `{"ph","fx","quit","ended"}`. This mutant is not equivalent to the
  original, unlike the removed `Done` guard. Not run.
- **`stale-native` and `override-refusal` anchors:** `if a == 1 || !res_in_session(&s) || s.ncl || s.det {` occurs once.
  The `override-refusal` anchor is the multi-line `if a == 1 {` + `s.ph = .Ended` + `s.end_r = 0` block at lines 151-153.
  A second `if a == 1 {` at line 174 is followed by `s.retires += 1`, so the full anchor is unique. Not run.
- **Nothing changed this pass** except this file. No production (`window/`) or gate source was edited.
- **Still never executed:** the edited `check.py`, the `done-absorbing` control, `stale-native`, `override-refusal`, the
  milestone controls, the consumer-leak control, the visibility probes and the final pinned-source check.

## Pass 4: static review only, nothing executed

`python3 -B scripts/odin_paths.py` and other tool-running commands were again refused. Read-only commands worked.

- **Last recorded gate run:** `.raven/resident-window-check.log` (run dir `.raven/resident-window.57n1ktla`) got past
  `lean-prove`, Quint, replay, all consumer scenarios in debug and speed, and the Lean negative control
  (`control-lean-false` exit 1, as expected; baseline and witness exit 0). It failed only at
  `control-outstanding-retire-mutated`: exit 0 where a failure was expected. That log predates the Retry 3 fix.
- **Retry 3 fix reviewed (`check.py:193`, `:676`):** `expect_fail=None` skips the exit-status check for that one control, and
  the control still has to find a first divergent column in the case's named set. Reading the code, it is consistent.
- **Weakness found and fixed in this pass:** with exit status ignored, a mutated replay that crashed or failed to
  build would produce no rows, and the row-count mismatch would have been accepted as a "detection". `control_production`
  now raises if the mutated replay printed no rows and no column diverged. Test-side change only; not run.
- **Not run in this pass:** the edited `check.py` (not even a syntax check), the other three production controls, the
  milestone controls, the consumer-leak control and the final pinned-source check. A first-run failure there is still possible.
- No production code (`window/`) was changed.

## Pass 3: still not executed

Read-only shell commands (`git status`, `ls`, `which`, `cmp`) ran. Every command that runs a tool was refused with
"requires approval": `.raven/raven lean prove tests/resident_window/Contract.lean` and
`mise exec -- python -B tests/resident_window/check.py`. No test, gate, proof or native run happened, so there is no
new exit status or log, and no source or gate was changed in this pass.

- `which` found `odin`, `mise`, `python3`, `lean` and `quint`, so the tools are installed. Only the approval is missing.
- `tests/resident_window/Contract.lean` is byte-identical to `.raven/co-inv.BwaClU8K/Contract.lean`. That is an earlier
  coordinator working copy, and I did not re-run it. I am citing its logs as hearsay from another session, not as
  evidence for this tree's `check.py`.
- `.raven/resident-window.uhvqcz97/logs` holds only `001-lean-eval-all` through `006-replay-run-speed`. That is a
  partial run and never reached Quint, the consumer or the controls. I did not read its contents.
- `.raven/resident-window-check.log` is from the older tree. Its last line is `lean-prove: exit 1`.

Whoever has approval should run the five commands in "Commands to run" below, in order, and read the first failing log.

## Evidence from the last coordinator run (before the Lean fix)

`mise run build:raven` exited 0. `mise exec -- python -B tests/resident_window/check.py` then passed:

| Gate | Result |
|---|---|
| `odin-version`, `quint-version`, `lean-version` | exit 0 |
| `deps-window` (requires `metal`, forbids `vendor/raven`, `tests/resident_window`, `status_item`, `scene_paint`) | exit 0 |
| `package-window-debug`, `package-window-speed` (`-vet`) | exit 0 |
| `lean-prove` | timeout after 300 s, **FAIL** |

The `lean-prove` log, `.raven/resident-window.wiug0_mu/logs/008-lean-prove.log`, shows
`failed to synthesize Decidable` for `zero_inv` and `boundary_inv`. Every gate after `lean-prove`
(Quint, replay, consumer, negative controls) has never run.

## Defects found in this pass (static review, unrun)

1. **`replay/replay_test.odin`** (earlier pass). It printed the number of trace files, which is 1, where `gate_replay`
   expects the number of `T` headers. It now counts `T` headers in `g_trace_count`.
2. **`Contract.lean` had three false lemmas.** `inv_pOpen`, `inv_pLive` and `inv_pQuit` claimed `Inv s → Inv (f s).1`
   for every `s`, but the primitives rely on guards that only `pTurn` enforces:
   - `pOpen` has no phase check. From Live with `starts = retires + 1` it yields `starts = retires + 2`, which
     breaks the owned-count conjunct.
   - `pLive` with `k = 2` from Idle jumps to phase 3 with `starts = retires`, which is wrong.
   - `pQuit`'s fallback sets `quit = 1` at phase 1, which breaks `quit = 1 → 3 ≤ ph`.

   These could not have been proved by `omega`. The earlier timeout hid them because `zero_inv` failed first.

   **Fix, with no weakening:** the lemmas gained the hypotheses `s.ph = 0`, `s.ph = 2` and `s.ph ≠ 1`. `inv_pTurn` supplies
   them with `by omega` from the `split` conditions, which already say `ph ∈ {0, 2, 4}`, `ph = 0` and `ph = 2`. The
   reachability theorems and `reach_inv` only use `pTurn`, so their statements are unchanged. This is unrun.
3. Earlier timeout fix (by the implementer): `simp [Inv, …]` instead of `decide`, and `OTHER_TIMEOUT = 900`. Not
   verified. The compile time of the case-split lemmas is unmeasured.

## Checked by reading, with no defect found

- **Preservation proofs:** I walked the `Inv` conjuncts against each primitive. These are preserved by hand analysis:
  `pBegin` refusal, `pAcquire` failure, `pStop`, `pNative`, `pDetach`, `pRetire`, `pCleanup`, `pEnded` and the serial
  carry in `pOpen`. Serial carry works because `elo = max` with `¬(ehi = max ∧ elo = max)` gives `ehi < max`.
- **Lean negative control:** `control_lean` is stricter than an earlier note claimed. It requires exit 1, exactly one
  `error:`, the mutated line number and the `decide ... is false` text for `first_open_starts`. A baseline and a
  passing witness run come first.
- **Mutation anchors:** the earlier pass found each anchor exactly once.

## Remaining risks (unrun)

- **Lean elaboration time and `simp_all [Inv]`:** about 20 case-split lemmas each simp a 40-conjunct hypothesis.
  They may be slow or leave goals `omega` cannot close. `inv_runRow` relies on `cases hs : step1 …` generalizing
  through the compiled `match`.
- **Lean control cost:** `control_lean` compiles `Contract.lean` three times with separate olean directories.
  Each run is bounded by `OTHER_TIMEOUT` (900 s).
- **Metal validation control:** the only injected native fault is a leak. This matches `implementation.md`.
- **Test output:** whether `fmt.printf` inside `odin test` reaches stdout unmodified is unconfirmed, and the replay gate
  depends on it.
- **`control_itf`:** it corrupts only the `fx` column.

## Commands to run (all unrun here)

From the checkout root, in the foreground:

1. `mise run build:raven`
2. `mise exec -- python -B tests/resident_window/check.py`, then read `.raven/resident-window-check.log` and the
   `logs/` under the new `.raven/resident-window.XXXXXXXX/`
3. `mise run verify:packages`
4. `mise run test:window`
5. `mise run test:status-item`

To iterate faster on the proof alone, run `.raven/raven lean prove tests/resident_window/Contract.lean` and read the
first error. Fix later errors only after earlier ones are cleared.

## Claim boundary

Not claimed: proof success, Quint or Lean trace agreement, replay, native execution, Metal validation, leak freedom,
debug or speed behaviour, or any negative control outcome. Changes in this pass are test-side only:
`Contract.lean` (guard hypotheses) and this file. `window/` was not modified.

## Pass 8 (latest tester turn): nothing executed

`python3 -B -c "import ast..."` (syntax check of `check.py`) and `quint typecheck tests/resident_window/lifecycle.qnt`
were both refused ("requires approval"). `which` shows `odin`, `mise`, `python3`, `lean` and `quint` installed.
The only command that ran was `grep -L '^#+test'` over `window/*_test.odin` and `tests/resident_window/*/*_test.odin`,
which listed no file, so every test-only file carries the tag. No new exit status, log or seed exists, and no gate,
source or production file changed. The Retry 8 caveat below still applies in full: the Retry 8 Lean, Quint,
replay, consumer and control edits have never been compiled or run. The coordinator's runs of `build:raven`, `check.py`,
`verify:packages`, `test:window` and `test:status-item` are the first execution.

## Status (Retry 8): all new work unexecuted

The Retry 7 status above predates the Retry 8 edits (B1-B5 of review.md). None of those edits was compiled or run:
every tool invocation needed approval that was not granted. The earlier coordinator evidence does not cover the new
Quint traces, replay runner, consumer witnesses, window tests or controls. The coordinator must run `build:raven`,
`check.py`, `verify:packages`, `test:window` and `test:status-item`. See `implementation.md`, "Retry 8".

## Pass 9 (latest tester turn): replay-build fix reviewed by reading only

**Evidence from the last coordinator run** (`.raven/resident-window-check.log`, run dir `.raven/resident-window.kh4_k_ey`):
steps 1-14 exit 0: both `window` package builds (debug, speed) and `deps-window`, `lean-prove` (177 theorems, 88 s),
`lean-olean`, `quint-typecheck`, directed `quint test`, random seeds 20261216 and 20261217 (80 traces, every phase 0-7
reached, 72 with reopen), and `lean-eval-all`; 3566 Lean-vs-Quint rows compared. Step 15, `replay-build-debug`, exited 1
(`@(init) procedures must be declared as "contextless"`). Final status 1; nothing after step 15 ran.

**Tried this turn:** `odin build` of the replay package, `odin version` and the `.raven/raven` and `python` gate runs
were each refused ("requires approval"). No new exit status or log exists from this turn, and no file other than
this one changed. `window/` and the production sources were not modified.

**Read-only review of `replay_test.odin` and `window/resident_hooks_test.odin`** (checked by hand, not compiled):
- `replay_save_args` is now `proc "contextless" ()`. It only reads `os.args` and writes two globals, so that is legal.
- `N_STATE`=26 and `N_COLS`=37. The `ST_KEYS` order and the `columns` order agree. The record field list matches
  `Resident_Observation`, and the previous-value block has 10 entries, which gives 26+1+10.
- `q.Model` fields (`actions`, `matches`, `selector`) and `q.integer`/`q.replay` signatures match
  `vendor/raven/quint-odin/replay.odin`.
- Possible compile risk, not verified: with `-vet`, a build without `WINDOW_RESIDENT_TEST_HOOKS=true` leaves the
  imports `json`, `strings`, `os` and `q` unused outside `when HOOKS`. The gate always builds with the define, so the
  gate is unaffected, but the "fails explicitly without the define" claim in the file header is untested.
- Risk: the `@(init)` shortening of `os.args` relies on `core:testing` reading the command line after init.
  I could not read the Odin runner source (outside the allowed directory), so this is unconfirmed.

**Unexecuted, and must be run by the coordinator:** `replay-build-debug` and everything after it: the replay run in
debug and speed and its 13 malformed-ITF negatives, the four production controls, consumer native scenarios with Metal
validation and memory checks, milestone and leak controls, visibility probes, the pinned-source check, `verify:packages`,
`test:window` and `test:status-item`. Hand-counted row numbers and diagnostics in `replay_negatives` and
`control_production` are the likeliest to fail on first execution.

Reproduce: `mise run build:raven && mise exec -- python -B tests/resident_window/check.py` (the log goes to
`.raven/resident-window-check.log`), then `mise run verify:packages`, `mise run test:window`, `mise run test:status-item`.

## Pass 10 (latest tester turn): consumer-build fix reviewed by reading only

**Evidence from the last coordinator run** (`.raven/resident-window-check.log`, run dir `.raven/resident-window.ge4aqm6h`):
`build:raven` and 45 `check.py` steps passed. That covers Lean (177 theorems), Quint, 27 directed and 80 random traces
(3566 rows Lean vs Quint vs production debug and speed) and the 13 malformed-ITF replay negatives in both modes. Step 46,
`consumer-build-debug`, exited 1 (`objc_msgSendSuper` redeclared against `core:sys/darwin/ObjectiveC`). Final status 1.
Nothing after step 46 has run.

**Tried this turn:** `odin build tests/resident_window/consumer ... -out:.raven/tester/...` and `odin version` were refused
("requires approval"). No new exit status or log exists from this turn. No production file and no gate was changed.

**Read-only review of `consumer/driver.odin` lines 1-90** (not compiled):
- The local `foreign` block now declares only `objc_setAssociatedObject`, `objc_getAssociatedObject` and
  `object_getClass`, so the redeclaration of `objc_msgSendSuper` is gone.
- `imp_sentinel_dealloc` calls `ObjC.objc_msgSendSuper` through a cast `proc "c"` pointer, the pattern already compiled in
  `status_item/native.odin:461` and `:479`.
- Unconfirmed compile risks: `receiver = cast(ObjC.id)self` and the `super_class` type taken from
  `intrinsics.objc_find_class`; the `-vet` unused-import check for `base:runtime`; `auto_cast imp_sentinel_dealloc`
  into `class_addMethod`.
- The witness design is sound on paper: each sentinel class increments `g_deallocated[kind]` on dealloc, and the sentinel
  never retains its target. Whether `NSWindow`, `MTKView`, the delegates and the menu are actually released after close is
  only decided by the native run.

**Unexecuted, and must be run by the coordinator:** `consumer-build-debug` and all later steps: consumer speed build, native
scenarios in debug and speed with Metal API and GPU validation and memory checks, dealloc witnesses, `control_milestones`,
the four production mutation controls, visibility probes, the pinned-source check, `verify:packages`, `test:window` and
`test:status-item`. The hand-counted row numbers in `control_production` remain the likeliest first-run failure.

Reproduce: `mise run build:raven && mise exec -- python -B tests/resident_window/check.py` (log in
`.raven/resident-window-check.log`), then `mise run verify:packages`, `mise run test:window`, `mise run test:status-item`.

## Hidden presentation (2026-12-27, GKT-079)

`check.py` builds the native consumer with `-define:WINDOW_HIDDEN_PRESENTATION=true`
(`window/hidden_darwin.odin`): the production resident backend, window, view, renderer and native
close, but the window is never ordered, made key or activated, and the owner update draws the view.
The `ordinary` scenario is left out, and a hidden build refuses it. A held-window control retains
one NSWindow and requires the reopen run to fail with `no window remains`.
`python3 -B tests/resident_window/check.py --interactive` shows real windows, takes focus and runs
every scenario, `ordinary` included.

Not established: the cause of the rare case where a natively closed, visible NSWindow is not
deallocated and the run later fails the accessory-policy check. A hidden window has no close
animation or key state, and 200 consecutive hidden reopen runs did not reproduce it, so hidden
runs do not show that it is repaired.
