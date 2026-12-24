# Window close requests

Status: implemented for slice `gekko-window-primitives`, base `5a7fe71`; see
[Implementation status](#implementation-status). The items under [Left open](#left-open) remain open.
"Current gap" describes the base commit. "Must" marks a requirement.

## Current gap

A Gekko consumer learns about a close only after it happened, and never learns about a quit.

| Fact | Evidence |
| --- | --- |
| The window delegate has `windowWillClose:` but no `windowShouldClose:`, so AppKit always closes. | `window/classes.odin:289`, `window/classes.odin:333` |
| A native close latches the stop gate. The consumer's next call is `close`, when the window is already gone. | `window/session.odin:289`, `window/session.odin:243`, `window/session.odin:767` |
| `Hooks` has no entry that can refuse. | `window/types.odin:152` |
| Gekko installs no application delegate, so `terminate:` exits the process. Not even `close` runs. | No `applicationShouldTerminate` in the repository; probe `nodelegate` |
| The fake backend cannot simulate a refused close or a quit. | `window/fake.odin` |
| Only one session runs per process. | `window/appkit.odin:176` (`run_claim`) |

Two points in the brief need correcting:

- **"Several windows" cannot happen natively today**, because `run_claim` serializes sessions. The
  rules below are written for several windows and tested with fakes. The native path has one.
- **`NSTerminateLater` must not be used.** See the first decision.

## User journey

1. The user edits a note and clicks the close button. Nothing is unsaved: the window closes.
2. With unsaved text, the window stays open and the application shows its own question.
3. Clicking close again, or Command-W, changes nothing while the question is open.
4. *Save* or *Discard* closes the window. *Keep* leaves it open, and a later click asks again.
5. Command-Q or Quit in the Dock asks the same way. *Save* then ends the process.
6. If several windows are open, the oldest is asked first. One *Keep* cancels the quit, and every
   window stays open.

## Decisions

- **A deferred quit answers `NSTerminateCancel`, then sends `terminate:` again once allowed.**
  With `NSTerminateLater`, `terminate:` does not return until the reply. It runs the loop in
  `NSModalPanelRunLoopMode`, so default-mode timers stop, and so does the resident turn callback.
  Worse, a second `terminate:` during that wait exits at once without asking the delegate. That
  would lose the very text this hook protects. Cancel and reissue has neither problem.
  The cost: a logout or restart is interrupted by an unsaved window and must be started again.
- **The hook is opt-in and changes nothing when nil.** No application delegate is installed, and
  `windowShouldClose:` answers YES, which is AppKit's behavior without the method.
- **`request_close` is teardown and never asks.** The new `perform_close` is the asking variant.
- **Requests are named by an id, not by `^Window`.** `run` frees its `Window` and the resident
  driver reuses the storage, so a late answer must not dereference a pointer.
- **A quit is refused while any question is open.** The user is already looking at one. This also
  avoids a surprise: a consumer that allowed a *close* may still plan to save in `close`, which
  never runs when the process quits.
- **A window that stops while a quit waits cancels the quit**, and the open question dies with it.
  The stopped window's `close` hook must still get its chance to save.
- **No new package.** The decisions share state with `window_stop` and `window_go_live`. They live
  in one platform-free file, and replay drives them through the fake backend.

## Public API

New file `window/close_request.odin`, with no Apple import:

```odin
Close_Id :: distinct u64 // zero is never issued

Close_Source :: enum u8 {
	Window, // the close button, performClose: or perform_close
	Quit,   // the application is asked to terminate
}

Close_Answer :: enum u8 {
	Refuse, // zero value: a hook that forgets to answer loses nothing
	Allow,
	Defer,  // answer later with complete_close
}

Close_Request :: struct {
	id:     Close_Id,
	source: Close_Source,
}

MAX_CLOSE_WINDOWS :: 16

perform_close  :: proc(w: ^Window) -> bool             // ask, then close; true if it closed now
request_quit   :: proc(w: ^Window)                     // as a Quit menu item; returns only if refused or deferred
complete_close :: proc(id: Close_Id, allow: bool) -> bool // answer a deferred request once
```

Append to `Hooks`, after `unattended_service`:

```odin
	// Optional. Asked before the user closes this window or quits the application. Called on
	// the main thread while Live, never after stop. Nil keeps AppKit's behavior.
	close_request: proc(w: ^Window, user: rawptr, request: Close_Request) -> Close_Answer,
```

### Consumer contract

- All three procedures belong on the main thread. `complete_close` on another thread returns false
  and changes nothing.
- Answer every deferred request. There is no timeout, because a timeout would lose text.
- **Allow means the text is safe now.** For a quit, AppKit ends the process: `close` does not run,
  and `complete_close` or `request_quit` may never return. Save first.
- To leave through normal teardown on a quit, call `request_close(w)` inside the hook. The quit is
  refused, `run` returns, and `close` runs.
- End your own sheet before allowing the close it asked about.
- The application must not set its own `NSApplication` delegate while this hook is used. Startup
  fails with `Failure.Delegate` and a diagnostic. The existing delegate is left untouched.

## Behavior

`window_close_requested(w) -> bool` answers `windowShouldClose:`. First match wins:

| State | Answer | Hook called |
| --- | --- | --- |
| No hook, not yet Live, or already stopped | close | no |
| This window has an open request | stay | no |
| A quit is waiting for an answer | stay | no |
| A sheet on this window, or an application-modal window | stay | no |
| Hook allows, or tears its window down | close | yes |
| Hook refuses or defers | stay | yes |

`window_quit_requested() -> bool` answers `applicationShouldTerminate:`. First match wins:

| State | Answer | Hook called |
| --- | --- | --- |
| Every window has just allowed a deferred quit | exit | no |
| No Live window has the hook | exit, as today | no |
| A quit is already waiting | stay | no |
| Any window has an open request, a sheet or a modal | stay | no |
| Otherwise | ask Live windows in the order they went live, one at a time | yes |

While asking: Allow moves to the next window, Refuse ends the quit, Defer stops and waits.
Allowed windows stay open until the process exits, so a later refusal costs nothing.

`complete_close(id, allow)`:

| State | Effect | Result |
| --- | --- | --- |
| Zero, unknown, answered, or its window stopped or its quit was cancelled | none | false |
| Hook still on the stack | Record the first answer. It applies only if the hook returns Defer. | true, then false |
| Window request, allow | Close the native window. The reason is `Native_Closed`. | true |
| Window request, refuse | Stays open. The next click asks under a new id. | true |
| Quit request, refuse | The quit ends. | true |
| Quit request, allow | Ask the remaining windows. If all allow, send `terminate:`. | does not return if the process exits |

## Invariants

1. With a nil hook, no native call, ledger entry, callback or result differs from today.
2. A window has at most one open request, and the hook is never called while one is open.
3. Ids are never reused in a process. An answer affects only the request it names.
4. A registered window is Live and not stopped. No hook call happens before Live or after stop.
5. `request_close`, failures and `windowWillClose:` never consult the hook.
6. The process exits through this path only if every registered window allowed this same quit.
7. A waiting quit has exactly one open request. If the quit ends, that request is dead.
8. No call waits, sleeps or runs a nested loop.
9. The fake backend runs the same decision code. It differs only in the four native effects below.

## Ownership and internals

`Window` gains `close: Close_State` at its end:

```odin
Close_State :: struct {
	order:    u64,          // registration order; zero while unregistered
	pending:  Close_Id,     // the one open request
	source:   Close_Source,
	asking:   bool,         // the hook is on the stack
	answered: bool,         // complete_close arrived while asking
	allow:    bool,         // that early answer
}
```

A private `@(thread_local)` registry holds a fixed array of 16 `^Window` in ascending order, plus
`quitting`, `last` (order of the last window that allowed) and `approved`. The id counter is a
global atomic. Thread-local storage keeps parallel fake tests apart and makes wrong-thread answers
harmless. There is no allocation.

- **Register** in `window_go_live`, right after `w.phase = .Live`. A 17th window fails with
  `Bad_Config`.
- **Unregister** in `window_stop`, right after `w.reason = reason`. Every path out of Live goes
  through it. Unregistering clears `w.close` and cancels a waiting quit.
- **`window_begin`** unregisters before `w^ = {}`. This compares addresses only, so uninitialized
  storage is safe.
- **Cancelling a quit** must also clear `pending` on whichever window holds the quit request.
  Without this a late allow terminates the process. The model found this bug in the prototype.
- **`close_ask`** uses `dispatch_begin` and `dispatch_end`, so teardown waits for the hook. After the
  hook it must clear `asking`, then compare `pending` with its own id before using the answer.
- After `close_now` or `terminate`, do not touch the window again.

`Backend` gains three entries at its end. `window_begin` returns `Bad_Config` if the hook is set
and one is nil, so existing custom backends keep working without the hook.

| Entry | AppKit (`window/close_darwin.odin`) | Fake |
| --- | --- | --- |
| `modal_busy(b, w) -> bool` | `attachedSheet` on the window or `modalWindow` on the application is not nil | `f.modal` |
| `close_now(b, w)` | `[window close]`; `windowWillClose:` then records the close | ledger `Close_Now`, then `window_native_closed(w)` |
| `terminate(b, w)` | `[NSApp terminate:nil]` | ledger `Terminate`; if `window_quit_requested()`, then `f.exits += 1` |
| delegate install, in acquire of `.Delegates` | see below | fails if `f.foreign_delegate` and the hook is set |

**Application delegate.** `GekkoAppDelegate` is one process-lifetime object that implements only
`applicationShouldTerminate:` (encoding `Q@:@`). `NSApplication` does not retain it, so it is never
released. `.Delegates` acquisition installs it when the hook is set and the current delegate is nil
or already ours. `ak_detach` removes it if it is still installed. A failed acquisition already
calls `ak_detach`.

### Failure paths

| Failure | Result |
| --- | --- |
| Foreign application delegate, or class registration refused | `Failure.Delegate`; the acquired prefix is released |
| Hook set, backend entry missing | `Failure.Bad_Config` before acquisition |
| GPU or other failure while a question is open | The window stops as today; the late answer returns false |
| Consumer never answers | The window stays open. `request_close` still works. |

### Modes

`run`, `run_retained`, `run_resident`, `run_unattended` and `run_resident_unattended` all support the
hook through their backends. After detach the delegate is gone, so a quit during a drain exits as
today.

## Package boundaries

- `close_request.odin` imports only `core:sync`. `close_darwin.odin` is tagged `#+build darwin` and
  `#+private`. `window` gains no dependency.
- The question itself (text, buttons, saving) belongs to the application.
- **Gekko gaps: none found.** Bukko can use this API without native code. The comparison of code
  duplicated between Emaki and Bukko was not done in this slice.

## Files

| Path | Change |
| --- | --- |
| `window/close_request.odin` | Add: types, registry, decisions, public procedures |
| `window/close_darwin.odin` | Add: delegate procedures, install and detach, native effects |
| `window/close_request_test.odin` | Add: tests below |
| `window/types.odin` | `Hooks.close_request`, three `Backend` entries, `Window.close`, all at the end |
| `window/session.odin` | Four small edits, listed in the instructions |
| `window/fake.odin` | Two ops, three script fields, three entries, the delegate check |
| `window/backend.odin`, `window/unattended_darwin.odin` | Entries in all four backends; install and detach |
| `window/classes.odin` | Register `windowShouldClose:` with encoding `B@:@` |
| `window/appkit.odin` | `Native_State.quit_attached: bool` |
| `tests/close_request/close.qnt`, `replay/main.odin` | Add: model and replay |
| `tests/close_request/consumer/main.odin` | Add: the unsaved-text example |
| `tests/close_request/consumer/driver.odin` | Add: native scenarios for the example |
| `tests/close_request/check.py` | Add: harness |
| `mise.toml`, `README.md`, `window/design.md` | Task, boundary line, documentation |

## Formal model

**Quint: `tests/close_request/close.qnt`.** Two windows, one process. Actions: open, press, quit,
complete (current, older, zero or future id), `request_close`, and relaunch after an exit. Each
action carries what each hook does if asked: refuse, allow, defer, call `request_close`, or complete
early and then defer. It also carries whether a modal is up.

`safe` requires: no hook call on a window that is not live or already has a request; an exit only
with the consent of every live window to this quit; open requests only on live windows, with
distinct issued ids; and a waiting quit exactly when one quit request is open. Consent is a ghost
set that production does not have.

Directed runs: `closeTest`, `reopenTest`, `quitOrderTest`, `quitRefusedTest`, `teardownTest`,
`reentryTest`. The replay drives `window_begin`, `window_acquire_next`, `window_enter_init`,
`perform_close`, `request_quit`, `complete_close` and `request_close` on two fakes. It compares
liveness, order, open request and source of each window, and the hook count, native closes, exit
and result.

**Lean: none.** There is no arithmetic, and the state space is small enough for the model.
The model does not cover AppKit, threads or the native delegate.

## Acceptance tests

### `window/close_request_test.odin` (fake backend)

Expected values follow from the tables above. Every test that sets the hook must stop its windows.

| Test | Expectation |
| --- | --- |
| `close_request_absent_matches_native_close` | Nil hook. The ledger of `perform_close` equals that of `window_native_closed` plus one `Close_Now`. Reason `Native_Closed`, one `close` call. `request_quit` gives `exits == 1`. |
| `close_request_answers` | Refuse: Live, no `Close_Now`. Allow: one `Close_Now`, reason `Native_Closed`. Defer: Live until answered. |
| `close_request_not_asked_before_live` | `front_script` calls `window_close_requested`: the window is Live, so it asks once. The same call from the `init` hook: true, no ask. |
| `close_request_modal` | `f.modal`: press and quit are refused with zero asks. After clearing it, press asks. |
| `close_request_late_after_teardown` | Defer, then each of `request_close`, `window_native_closed` and `window_fail`. The answer returns false. Reopen in the same storage: the old id returns false and the window stays Live. |
| `close_request_wrong_thread` | `complete_close` from a second thread returns false; the main answer still works. |
| `close_request_bad_backend` | Each of the three entries set to nil in turn gives `Bad_Config`, with an empty acquire ledger. With a nil hook, startup succeeds. |
| `close_request_foreign_delegate` | `f.foreign_delegate` gives `Failure.Delegate`; earlier slots are released once. With a nil hook, startup succeeds. |
| `close_request_capacity` | Sixteen windows register. The 17th fails with `Bad_Config`. Stopping one admits another. |
| `close_request_context_and_depth` | The hook runs with the saved context at `depth == 1`. `window_cleanup` inside it returns false. |
| `close_request_from_key_hook` | `perform_close` inside a key hook closes. The dispatch ends once and cleanup succeeds afterwards. |
| `close_request_retained_and_resident` | Refuse, then allow, in `ret_run_retained` and in the resident driver with a fake. Each reports `Native_Closed` and one `close`. |

### Native scenarios

`consumer --scenario NAME`, one process each, on a window that is never ordered. The driver plays
the user with `performClose:`, a click on `standardWindowButton:`, and `terminate:`. It runs from
`unattended_service`, inside `Config.unattended`, whose five-second stall bound stops a hang.

| Scenario | Expectation |
| --- | --- |
| `close` | Dirty: `performClose:` asks once. A second one, a click and `perform_close` do not ask. Keep: still open on the next turn. The click asks again; Save closes. One save, one `close`. |
| `clean-close` | Allow closes at once; `Native_Closed` |
| `late` | `request_close` with an open question returns from `run`. The old id is dead after destroy and in the next session. |
| `quit` | `terminate:` asks and returns. A second one does not ask or exit. Keep: still open. A pending close refuses a quit. Save: the process exits 0 with three asks, one save and no `close` call. |
| `clean-quit` | One ask, then exit 0 |
| `modal` | The window claims an `attachedSheet`, then the application claims a `modalWindow`, through temporary subclasses. No ask in either case; asks afterwards. |
| `foreign` | An existing delegate gives `Failure.Delegate` with a diagnostic and stays installed |
| `nohook`, `nohook-quit` | No delegate installed, no ask; close and exit as today |

A scenario passes only with exit code 0 **and** its final `PASS name` line. Quit scenarios print
that line from an exit handler, so an early exit with code 0 does not count.

### Example

`consumer/main.odin` uses only the public `window` API plus Metal clear colors. Typing makes the text
dirty. While a question is open, S saves, D discards and Escape keeps. Command-W calls
`perform_close` and Command-Q calls `request_quit`. The window is gray when saved, blue when dirty
and amber while asking. Run without arguments, it opens a visible window; checks never do that.

### Mutation controls

Copy `window`, `metal`, `vendor/raven/quint-odin` and `tests/close_request` for each case. The
unchanged copy must pass first. Each anchor must match exactly once, and the mutant must compile.

| Control | Edit | Must fail |
| --- | --- | --- |
| `stacked` | Drop `w.close.pending != 0 \|\|` from `window_close_requested` | Replay of `closeTest`, and `close`: "a repeat asked again" |
| `stale-quit` | Do not clear `pending` when a quit is cancelled | Replay of `teardownTest` |
| `refusal-ignored` | Treat Refuse as Allow in the quit loop | Replay of `quitRefusedTest` |
| `newest-first` | Pick the last window instead of the first | Replay of `quitOrderTest` |
| `blocked-teardown` | Make `window_request_close` ask first | Replay of `reopenTest` |
| `terminate-later` | `TERMINATE_CANCEL` becomes 2 | `quit` hangs inside `terminate:`; a 5 s timeout and no `PASS` line is the expected result |
| `foreign-replaced` | Skip the foreign delegate check | `foreign` |
| `sheet-ignored` | Ignore `attachedSheet` | `modal` |
| `corrupt-trace` | Change one `asks` value in a copied trace | Replay, naming the step and `asks` |

## The `verify:close-request` task

Add to `mise.toml` after `verify:file-sheet`, and add `"verify:close-request"` to
`[tasks.test] depends`:

```toml
[tasks."verify:close-request"]
description = "Verify close and quit requests: fake-backend tests, Quint replay through the window owner, native delivery on a never-shown window, unsaved-text consumer and mutation controls"
depends = ["build:raven"]
run = "python -B tests/close_request/check.py"
```

Add to `verify:packages`, after the `tests/resident_unattended/consumer` line:

```sh
production_deps tests/close_request/consumer --require window --require metal --forbid status_item --forbid scene_paint --forbid bridge --forbid ui
```

`check.py` follows the structure of `region_blur/check.py` without importing it. It runs:

1. **Tools and hygiene.** Odin version, `quint`, `.raven/raven`. `close_request.odin` imports only
   `core:sync`. No `window/*.odin` file contains `NSTerminateLater` or
   `replyToApplicationShouldTerminate` outside a comment. `consumer/main.odin` has no
   `core:sys/darwin`, `AppKit` or `objc_send`.
2. **Model.** `.raven/raven quint check`, then directed traces with `--out-itf`. The set of trace
   names must equal the six above. Then
   `RAVEN_RUNNER=tests/close_request/replay .raven/raven quint test tests/close_request/close.qnt safe 100 60 12345`.
   Replay the directed traces and require `Replayed 6 traces`.
3. **Fake tests.** `odin test window -vet` in `-o:none` and `-o:speed`, with
   `ODIN_TEST_INLINE=true`, `ODIN_TEST_THREADS=1`, bad memory fatal and
   `ODIN_TEST_NAMES` limited to the new tests. The number run must equal the number declared.
   `test:window` runs the whole package.
4. **Native scenarios.** Build the consumer in both modes. Run the nine scenarios **one after
   another**, 10 s limit each. Each takes under a second.
5. **Mutation controls**, at most three at a time.
6. **Unchanged sources.**

Keep logs and a manifest in a unique `.raven/close-request-check.*` directory. Use a private run
directory from `scripts/odin_paths.py` for `TMPDIR`, `TMP` and `TEMP`. End with
`CLOSE REQUEST CHECK PASS` or `CLOSE REQUEST CHECK FAIL: <reason>`. Never retry a failed step.

## Implementation status

2026-12-24. The API, behavior, invariants, model, replay, fake tests, example, native scenarios,
mutation controls and the `verify:close-request` task are in the checkout. `test:window` runs 309
tests (297 before, 12 new). These mise tasks exited 0: `verify:close-request`, `test:window`,
`verify:resident-window`, `verify:window-retirement`, `verify:file-sheet`, `test:ui`,
`verify:packages`, `verify:unattended-window` and `verify:resident-unattended`. The full
`mise run test` was not run.

One difference from the task description below: the mutation controls run their native scenarios one
at a time as well. Their builds and replays still run up to three at a time.

Not verified: a visible window (so the example's keys and colors), a real sheet, a real modal
session, a real logout and a quit Apple event through the production delegate.

## Implementation instructions

The prototype is in the notes directory under `prototype/`. It holds complete versions of both new
window files, the model, the replay, the consumer and driver, `edits.patch` for the existing files,
and `mutants.py` with exact mutation anchors. Review it against this document rather than trusting
it, and add the comments that `edits.patch` omits.

1. Run `mise run build:raven` and `mise run test:window` for a baseline (297 tests).
2. Edit `types.odin`: append the hook, the three backend entries and `Window.close`. Never insert
   fields in the middle.
3. Write `close_request.odin`: `close_backend_ok`, `close_register`, `close_unregister`,
   `close_cancel_quit`, `close_ask`, `window_close_requested`, `window_quit_requested`,
   `close_quit_advance`, then the three public procedures.
4. Edit `session.odin` in four places: `window_begin` (unregister before the reset, and add
   `close_backend_ok` to the `Bad_Config` test), `window_go_live` (register), `window_stop`
   (unregister). Do not change lines that `tests/geometry_startup/check.py:74` uses as anchors.
5. Edit `fake.odin`. Append `Close_Now` and `Terminate` to `Fake_Op`. Add `modal`,
   `foreign_delegate` and `exits`. Check `foreign_delegate` before `fail_tracking`.
6. Run `odin check window -vet -no-entry-point` and `mise run test:window`. All old tests must pass
   unchanged.
7. Write `close_darwin.odin`. `windowShouldClose:` must answer YES for an unbound delegate or a
   foreign sender, and must open an autorelease pool like its neighbors.
8. Add `quit_attached`, the class method, the entries in all four backends, `ak_quit_attach` after
   the first `bd_verify_install` in `.Delegates`, and `ak_quit_detach` as the first line of
   `ak_detach`.
9. Write `close_request_test.odin`.
10. Add the model and replay. Run the six directed runs and 100 random traces.
11. Add the example and its driver. Run all nine scenarios in both build modes.
12. Write `check.py`, then the mise task, the `[tasks.test]` entry and the `verify:packages` line.
13. Document: a "Close requests" subsection under "Native window" in `README.md` with the consumer
    contract, and one paragraph in `window/design.md` pointing here.
14. Run `test:window`, `verify:resident-window`, `verify:window-retirement`, `verify:file-sheet`,
    `test:ui`, `verify:packages` and `verify:close-request`. Also run `verify:unattended-window` and
    `verify:resident-unattended`, because their backend changes. Report each exit status and log.

## Left open

- **Bukko and Emaki wiring.** Bukko adopts the hook in its own slice.
- **Several native windows.** They need changes to `run_claim`. The rules here already cover them.
- **Windows that Gekko does not own**, such as an application's `NSPanel`. A quit does not ask them.
- **Edits after an answer.** In a quit with several windows, text typed into a window that already
  allowed is not asked about again.
- **Resuming a logout** that an unsaved window interrupted.
- **An application with its own `NSApplication` delegate.** It would need a public way to forward
  `applicationShouldTerminate:`.
- **Real sheets, real modal sessions and a visible window.** Checks simulate the first two and never
  show a window.

## Design evidence

All work ran in private accessory processes that showed no window.

**AppKit probes** (`probe-close.m`, `probe-quit.m` in the notes):

| Question | Result |
| --- | --- |
| Does `performClose:` reach the delegate on a window that was never ordered? | Yes, for windows and panels. NO keeps it open; YES posts `windowWillClose:`. So does a click on the close button. `close` skips the question. |
| What does `NSTerminateLater` do to the caller? | `terminate:` returned only after the reply. Common-mode timers, posted events and, when called outside the main queue, main-queue blocks still ran. Default-mode timers did not. |
| A second direct `terminate:` during `NSTerminateLater`? | `applicationWillTerminate:` and exit, with no second delegate call, both with and without `NSApp run`. A second quit Apple event was held until the reply. |
| Cancel, then `terminate:` again? | Each request reached the delegate and returned. Timers kept running. The approved one exited 0. The same held for a quit Apple event. |

**Prototype:**

- The 297 existing window tests passed, and nine existing consumers and demos type-checked unchanged.
- The six directed traces and 100 random traces replayed without a mismatch. The random traces
  reached every operation, with both results where both are possible, and 642 states with a quit
  waiting. 20,000 random runs of up to 60 steps found no violation of `safe`.
- The nine scenarios passed in both build modes.
- Every control in the table failed as stated.

**One unexplained failure.** While nine scenarios ran in parallel, `late` failed once because the
process was not inert at the end. The check did not say which condition failed. 273 further
scenario runs, most of them parallel, did not repeat it. The driver now prints the policy, active,
running and key state, and `check.py` runs scenarios serially. If it recurs, treat it as a finding.

**Baseline** on the unchanged checkout: `test:window`, `verify:window-retirement`,
`verify:file-sheet`, `test:ui`, `verify:packages` and `verify:resident-window` all exited 0. The last
took about six minutes. `verify:unattended-window` and `verify:resident-unattended` were not run.

Not run at design time: `verify:close-request`, the tests in `close_request_test.odin`, and the
example in a visible window. See [Implementation status](#implementation-status) for the first two.
