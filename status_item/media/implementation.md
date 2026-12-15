# Status item image pairs and long tooltips: implementation

Implements [design.md](design.md) as approved in [design-review.md](design-review.md), on top of the
baseline [status_item/design.md](../design.md). Scope is `status_item/` only.

## Verification status: nothing below has been executed

This author's shell refused `odin`, `lean`, `.raven/raven`, `quint` and any python invocation, so
**no compile, proof, test, replay or gate result exists for this change.** Every file was written with
Read, Write and Edit only. The command node must run, in order:

1. `mise exec -- python -B status_item/check.py` (the single acceptance gate; it runs everything below).
2. On failure, read the newest `.raven/status-item.*/summary.log`, `manifest.json` and logs, then
   `.raven/status-media-check.log` (the coordinator's transcript, never written by the gate).

Unchecked commands: `odin test status_item/state` (debug, speed), `odin build -build-mode:test` of the
facade tests, `.raven/raven lean prove|olean status_item/Contract.lean`, `lean --run status_item/Eval.lean`,
the oracle build and run, `quint typecheck|run`, the replay builds and runs, the example `--smoke`, and all
nine controls. Treat every one as unverified until the gate prints `PASS`.

## What changed

| File | Change |
| --- | --- |
| `state/state.odin` | `Image_Pair`; `images` on `Spec` and `Row` (appended, so named literals still compile); `MAX_TOOLTIP`, `MAX_STRIP_W/H`, `MAX_IMAGE_BYTES`, exact scale bit constants; `valid_text` shared by `valid_string` (1024) and `valid_tooltip` (16384); `slice_span_ok` (negative counts, nil with positive count, multiplication overflow, pointer-end wrap) applied to strings, sections, rows and pixel storage; `icon_length` returns the sentinel `U64_MAX` outside 4096 x 512 before multiplying; `present_cost`, `pair_cost` (destination extents as parameters), `debit`, `valid_button_media`; `normalize` keeps its signature and delegates to `normalize_budget`; `validate_spec` threads one allowance through button then every section; rejection and abort and commit clear the whole plan. |
| `status_item.odin` | `Image_Pair` alias; separate status-bar and status-item fault seams in `attach`. |
| `native.odin` | `make_image` split into `make_rep` (one AppKit-owned representation, stride and plane validated before any stride product, per-row copy, point size) and `assemble_image` (one NSImage, one representation per member, explicit template flag, image witness attached right after `own` and outside any seam); `make_pair_image`; row images set on the owning `NSMenuItem` after the +1 row is registered in the partial table, local +1 released after the item retains it; shared color-space string as a graph temporary acquired whenever any image exists; `NSImageScaleNone` (`NS.UInteger(2)`) on the button; seam tracing (`fault(loc := #caller_location)`, row and member context) for tests. Graph still holds only native references. |
| `native_test.odin` | New `media_content`, `media_actions`, `media_faults`; `fault_injection` rewritten as exhaustive 1..N plus N+1 (legacy paths); `stress_witness` gains a media replacement and teardown loop. |
| `state/media_test.odin` | Eight portable tests (names in `REQUIRED_STATE_TESTS`). The obsolete 1025-byte tooltip rejection became an acceptance. |
| `example/main.odin` | `--smoke` adds `media_smoke` with a distinct `MEDIA_SMOKE ok=1 ...` witness through the public API only. |
| `Contract.lean`, `Eval.lean`, `oracle/main.odin` | Media model, theorems, the `media` corpus kind and the production driver (see `impl-notes-proof.md`). |
| `lifecycle.qnt`, `replay/main.odin` | Spec kinds 7..10, directed `media` (seed 17, budget 64), real backed pairs (see `impl-notes-replay.md`). |
| `check.py` | See below. |

### check.py

* Run directory is created before any probe; `ODIN_BUILD_ROOT` points inside it and `odin_paths.py` is
  resolved before anything else changes the environment; the private scratch run is created under it.
* Children run in an owned process group (`preexec_fn=os.setpgrp`, no detached session), the group is
  killed on timeout and swept after exit. The review asked for `process_group=0`; the interpreter on this
  machine is Python 3.9, which lacks it, so `setpgrp` gives the same group semantics.
* Native tests: `odin build -build-mode:test` (300 s ceiling) and a separate execution of the test
  executable under the 30 s watchdog, for the worker test and every scenario in debug and speed. State
  tests keep `odin test`.
* New hygiene: the media test file, the new tests and theorems, state constants, and a structural check
  that `Graph`, `Slot`, `Route`, `Registry`, `Event` and `Token` hold no string, slice, image, spec, plan or
  closure. `DECISION_PROCS` gained the new state decisions.
* New evidence: `MEDIA_SMOKE` witness, source inventory before and after in the manifest, the prior
  `.raven/status-media-check.log` tail is printed on start.
* Five new single-change controls, each after a staged pristine success on identical inputs, with source
  digests verified (only the mutated file differs) and compiler dependency paths checked to be the staged
  copies: pair geometry (height check dropped, oracle group 3), skipped later row debit (oracle group 15),
  tooltip limit 16385 (state test), `prepare_update` clearing events before commit (replay step 7, field
  `q`), second representation omitted (`media_content`, "representations, want 2"). The four existing
  controls are unchanged; the gate now requires nine.

## Review notes

1. Signed-invalid and nil-with-positive-length descriptors cannot be built from a real slice, so the
   oracle rejects such corpus lines and the corpus never contains them; Lean models them (`neg`) and the
   guarded portable `forged_descriptors` test builds them. Degenerate (length, selector) text pairs are
   rejected by both Eval and the oracle; the corpus case (1, 1) was removed.
2. Image witness attaches inside `assemble_image` directly after `own`, outside `fault()`.
3. Exact 16 MiB (12 maximal pairs + 512 x 512 legacy) is accepted and the +20 byte minimum pair is
   applied to that fixture in the portable test, the oracle corpus and Lean.
4. `NS.UInteger(2)` for `setImageScaling:`; `icon_length` returns `max(u64)` as the sentinel.
5. Status-bar and status-item seams are separate; the native seams are traced by procedure, line, row and
   representation index; test and execution timeouts are separate (see above).

## Retry 1: repair of the failed `lean-prove` step

`.raven/status-media-check.log` showed the gate stopping at `lean-prove` (exit 1): Lean 4.36.0 turns the
deprecation of `if_pos` / `if_neg` into an error (13 uses, all in the new media theorems:
`member_cost_packed`, `pair_present_facts`, `debit_fold_eq`, `debit_fold_remainder`,
`budget_late_row_rejected`, `revision_late_excess`). Fix: `Contract.lean` now defines two local lemmas
`mite_pos` / `mite_neg` (each closed by `simp [h]`) and the 13 rewrites use them. No theorem statement
changed, nothing was admitted, no axiom was added, and the required theorem inventory in `check.py` is
unchanged. Later gates never ran on the prior attempt, so they remain unverified, as listed above.

This retry's shell again refused `.raven/raven lean prove`, so the repair itself is **unverified**:
the command node must re-run `mise exec -- python -B status_item/check.py`. If `simp [h]` does not close
a helper, or another deprecation surfaces, the first new `lean-prove` log shows it.

## Retry 2: repair of the failed `deps-facade` step

`.raven/status-media-check.log` now shows Lean (144 theorems), the debug and speed oracle builds and the
11496-case oracle comparison passing; the gate stopped at `deps-facade` (exit 1). Cause: the new
`seed_events` / `drain_events` helpers in `native_test.odin` used the bare name `MAX_EVENTS`, which is a
`status_item/state` constant that the facade does not re-export (it re-exports only `MAX_SLOTS`). Fix: those
uses are now `st.MAX_EVENTS`. A grep found no other unqualified state constant in the facade tests. This
shell refused the compiler and gate commands again, so the repair is **unverified**. The gate resumes after
`deps-facade` with the facade test build, native runs, replay and controls, none of which has executed yet.

## Retry 3: repair of the failed `test-state-debug` step

Log: `.raven/status-media-check.log` (evidence `.raven/status-item.l0cuboro/logs/028-test-state-debug.log`).
Lean, oracle (debug and speed, 11496 cases each), dependency and package builds, and negative baseline all
passed; only `state.independent_slots` failed (`state_test.odin:480`, expected Stale, got Accepted).

Cause: the test is byte-identical to HEAD and `send`/`choose_slot`/`commit` are unchanged. Two first
attachments to two slots both get lifetime 1 (lifetime = per-slot serial + 1), so
`Token{0, h1.lifetime, 1}` legitimately matches slot 0 (lifetime 1, revision 1). The assertion was wrong
at HEAD, not broken by this feature. Fix: the test now detaches and reattaches slot 0 first (lifetime 2,
asserted) so slot 1's lifetime 1 really differs, which is what the comment always claimed. Production
code was not changed, so the contract is unchanged.

Unverified: my shell refused `odin test`, so this edit has not been run. The gate stops at the first
failure, so steps after `test-state-debug` (state speed, native tests, replay, controls) have never run;
expect further findings there.

## Retry 5: example smoke failure

The attempt-4 gate ran through every state, worker, native (debug and speed), Lean, oracle and replay step and
failed only at `example-smoke-debug`. The log shows `MEDIA_SMOKE ok=1 steps=8 failures=0` and
`SMOKE ... failures=1` with `SMOKE check failed: cleared both`. That check belongs to the baseline smoke path,
not the media path: the scripted command list `{TOGGLE, ICON, TITLE, ICON, TITLE, 99}` toggled icon and title
twice each, so both ended shown while the assertion expected both cleared. Fix in
`status_item/example/main.odin`: the list is now `{TOGGLE, ICON, TITLE, 99}`, which clears each once and keeps
the blank-item path and the "unknown command ignored" step. No production or gate code changed; check.py
matches the step count with `\d+`, so the changed count needs no update.

Unverified: my shell refused `odin build` and the smoke run, so this edit has not been run. The command node
must re-run the gate; `example-smoke-speed` and any later step (such as the mutation controls) have never run.

## Risks to look at first when the gate runs

* Lean: the `simp`-closed iff proofs (`absent_canonical`, `memberOk_iff`, `complete_iff`, `text_accepts_iff`,
  `pair_present_facts`) and the `decide` evaluations of the budget theorems were written without a
  compiler.
* Odin: `-vet` shadowing and style on the new test helpers; implicit slice literals passed as `[]u8`
  arguments in `media_test.odin`; `or_return` in the oracle; `transmute` between `[2]int` and strings or
  slices in `forged_descriptors`.
* AppKit: `performActionForItemAtIndex:` on a disabled item (the test only requires that nothing is
  queued); `NSBitmapImageRep` stride and plane for the largest representations.
* The 30 s native limit versus the exhaustive `media_faults` scenario in debug mode.

## Separate integration follow-up (not part of this change)

* No external positional `Spec` or `Row` literal exists in the checkout outside `status_item/`; any
  future consumer must rebuild with the appended `images` fields.
* `-build-mode:test` is assumed to exist in the pinned Odin; if it does not, the native gates cannot
  separate build from execution and the gate must be revised (no fallback is implemented).
* Host display behavior (tooltip timing, menu presentation, rendering) is outside the contract and is not
  claimed.

## Retry 6 repair (verify attempt 5)

The only failing step in `.raven/status-media-check.log` was `quint-typecheck` (QNT101: the action
`put` in `lifecycle.qnt` redefined Quint's built-in `put`). All Odin, Lean, oracle, native, example and
speed steps in that log had exit 0. Fix: renamed the action to `record_op` at its definition and all 10
call sites in `status_item/lifecycle.qnt` (no semantic change). No other defined name was found to clash
with a Quint built-in. `check.py` and `replay/main.odin` never referenced `put`.

Unverified by this worker (shell refused `quint typecheck`): the typecheck and the later steps that
follow it in `check.py` (Quint run/trace/ITF replay, mutation controls). The command node must run them.

## Retry 7 repair (verify attempt 6)

The log shows Quint typecheck, Lean, oracle, replay and native steps passing; the only failure was
`control-media-late-row-debit-build-mutant`: the mutant replaced `!debit(remaining, cost)` with `{ if !ok`,
leaving `cost` unused, which `-vet` rejects (the mutant did not build, so it never reached the
Lean comparison). Fix in `status_item/check.py` (`gate_controls`): the single-change mutant is now
`!debit(remaining, cost * 0)`, which keeps `cost` used, builds under `-vet`, and still skips the row debit
so group 15 must diverge from Lean. Production source is unchanged.

Unverified by this worker (the shell refused `mise exec -- python3 -B status_item/check.py`): the full
gate, including this control and the remaining controls after it (tooltip, abort-queue, second-rep).
The command node must run it.

## Retry 8 repair (verify attempt 7)

The log showed every step passing up to `control-media-tooltip-limit-mutant`, which exited 0 (expected
failure). Cause: `tooltip_limits` in `status_item/state/media_test.odin` built its boundary cases from
`MAX_TOOLTIP`, so changing the constant to 16385 moved the tests with it and nothing failed. Fix: the
test now pins the contract values as literals (16383, 16384, 16385, 32768) so the mutant fails with
"tooltip of 16385 bytes", which the control checks for. Production source and `check.py` are unchanged.
The 21-test count is unchanged (no tests added or removed).

Unverified by this worker (the shell refused `mise exec -- python3 -B status_item/check.py` and in-place
edit commands): the full gate, including the tooltip control and the abort-queue and second-rep controls
that run after it. The command node must run it.

## Review repair (review attempt 1)

1. `state.valid_text` now calls `slice_span_ok(n, raw_data(s), 1)` (negative length, nil with positive
   length, pointer-end wrap) before indexing, as `design.md` requires. `forged_descriptors` gained wrapping
   string cases (title, tooltip, row label) and wrapping pixel-slice cases (legacy icon, both pair members,
   row pair).
2. `normalize_budget` starts with `p^ = {}` and clears the whole plan on every `false` return through a
   named-result `defer`. `prepare_attach` and `prepare_update` call `abort(c)` first, so a reused
   `Candidate` never keeps a plan after an early rejection. `media_test.odin` asserts `p.n == 0`, an empty
   `p.rows[0].title` and `pair_absent(p.rows[0].images)` after rejected `normalize` calls in
   `forged_descriptors`, `media_sources` and `image_budget`.
3. `control_second_rep` in `check.py` now mutates only the row-image site in `native.odin`
   (`make_pair_image(f.images, g.space)` becomes `make_image(f.images.one, g.space)`), requires a
   row-indexed `[N]: 1 representations, want 2` diagnostic and rejects any button-strip (`[-1]`) failure.

Unverified by this worker: every shell command was refused, including `odin test` and
`status_item/check.py`. The edits were made with Edit only. The command node must run the full gate. The
earlier "NOT VERIFIED" headers stay accurate for this revision.

## Repair after gate run `status-item.t_c0ugm_`

That run passed Lean (prove, olean, eval) and then failed at `oracle-build-debug`: under `-vet`, the inner
`cost, _, ok := pair_cost(...)` in `normalize_budget` shadowed the named result `ok` that the new failure
`defer` reads. The inner variable is now `cost_ok` (`state/state.odin`). No other shadowing of `ok` exists
in `normalize_budget`.

Unverified by this worker: the shell refused `odin check` and `status_item/check.py`. The command node must
re-run the full gate; every stage after `oracle-build-debug` has not run on this revision.

## Repair after gate run `status-item.vfmxhfas`

That run passed every stage through the media-pair-geometry control and failed in `media-late-row-debit`
with `mutation anchor ... occurs 0 times`: the `ok` -> `cost_ok` rename in `normalize_budget` made the anchor
text in `status_item/check.py` stale. The anchor and its replacement now read
`if !cost_ok || !debit(remaining, cost) {` -> `... debit(remaining, cost * 0) {`, which occurs exactly once
in `state/state.odin` (line 379). The three review findings (string span check, plan clearing on rejection,
row-only second-representation control) were already in the tree at this revision.

Unverified by this worker: the shell refused `status_item/check.py`. The command node must re-run the full
gate; `media-late-row-debit` and the later controls (`media-tooltip-limit`, `media-abort-loses-queue`,
`media-second-rep`) have not run on this revision.
