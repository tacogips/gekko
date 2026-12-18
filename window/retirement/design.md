# Retained window retirement

Proposed contract for the 8fb9f78 session. The unit of ownership is one stopped
window and every resource reachable from its callbacks. The process may have
one such owner. An editor can regain control while a command is late, reconcile
its own command records and release its painter on the main thread. Gekko
never interprets media, document state, painter internals or loan policy.

## Public surface in window

These are proposed Odin signatures for macOS. The renderer type is the same
metal.Renderer aliased by gpu.Renderer and Frame.renderer.

```odin
Retirement :: distinct u64
Retirement_Status :: enum u8 { Invalid, Pending, Done, Wrong_Thread, Busy, Stale }
Retirement_Report :: struct {
    status: Retirement_Status,
    owner: Retirement,
    result: Result,
    timed_out: bool,
}
Retained_Hooks :: struct {
    live: Hooks,
    disposition: proc(user: rawptr, sequence: u32, committed: bool),
    reconcile: proc(user: rawptr, renderer: ^gm.Renderer, snapshot: Gpu_Snapshot) -> bool,
    release: proc(user: rawptr, renderer: ^gm.Renderer),
}
run_retained :: proc(config: Config, hooks: Retained_Hooks, user: rawptr, budget_ns: i64) -> Retirement_Report
retirement_progress :: proc(owner: Retirement) -> Retirement_Report
```

Require live.init, live.draw, live.close and all three additional procedures.
Other live hooks have their existing optional signatures. Existing run and
run_resident retain their blocking semantics, close timing and result ABI.
Retained callers must supply a shutdown-aware close hook. A legacy hook that
frees state at close is unsafe here. For the new entry only, live.close is a
one-shot **notification** and the host's revocation point. It may run before
GPU completion. It must stop producers, unpublish session and renderer
references, cancel service sources, remove host input/IME bindings, and close
admission to new work synchronously. Existing borrowers can finish using
their pinned records. It cannot wait for them or destroy their targets.
Reconcile and release are the only subsequent host calls from the driver.

Pending always carries the same nonzero token and an owned Result snapshot.
Done always carries zero and the final Result, including early startup errors.
Only Done ends this attempt's borrows. Success requires Done and result_ok.
Never use result_ok on an intermediate snapshot as permission to free.
Invalid is the zero report and never emitted. Wrong_Thread, Busy and Stale
are call errors, return zero payload and leave any existing owner untouched.
Keep the original handle on call errors. A handle is an opaque checked alias,
not a pointer or a second ownership share. Do not manufacture identifiers.
There is no abandon, destructor on copy, forced finish or hidden worker.

### Host example

```odin
// app and its allocator live outside this call and every subsequent turn.
app.report = win.run_retained(cfg, shutdown_hooks, app, 20_000_000)
if app.report.status == .Pending {
    // Keep app pinned. Schedule a later owner turn, then return to the host.
    schedule_turn(app)
} else if app.report.status == .Done {
    finish_attempt(app, app.report.result)
} else {
    report_call_error(app.report.status)
}

// In one scheduled main-thread turn, outside callbacks and the old loop
if app.report.status == .Pending {
    next := win.retirement_progress(app.report.owner)
    switch next.status {
    case .Pending:
        app.report = next
        schedule_turn(app)
    case .Done:
        app.report = next
        finish_attempt(app, next.result)
    case .Invalid, .Wrong_Thread, .Busy, .Stale:
        report_call_error(next.status) // preserve app.report
    }
}
```

For example, store a per-draw record before registering gpu.on_complete.
At disposition mark it committed or retire its unsubmitted reservations.
In reconcile consume a bounded batch of individually published observer
results, update frame and painter records, return eligible texture loans and
answer false until all outstanding borrowers and cancellation acknowledgements
are gone. A host can deliberately answer false for another turn at zero debt.
Return true only when release can synchronously and infallibly finish. In
release destroy the dependent objects using the supplied renderer, invalidate
all retained aliases and return. The host can then drop its outer state on
Done, even if the final result reports a timeout.

## Integration and ownership

* Add a platform-free Odin package at window/retirement. Export State, Phase,
  Event, Effect, start, step and delay corresponding to the Lean declarations
  below. No window, metal, AppKit, GPU or application imports. Both window
  and the relative-import replay call these operations directly. Keep the
  driver, token slot, context and native effect helpers private in window.
  No new dependency from gpu or metal. Use Odin dev-2026-12.
* Check NS.Thread.isMainThreadStatic before touching mutable owner state or
  creating a pool, even for fake backends. Reject an off-thread entry or
  progress with Wrong_Thread. Then run_retained must win appkit.odin's
  run_claim before preflight or allocation. A failed claim returns Done with
  Nested_Run for this new attempt. The same guard excludes ordinary and
  resident runs, even during free, autorelease drainage and the gap between
  progress calls. No change of application policy, reuse of app state,
  external NSApplication.run, renderer reset or new window while pending.
* Under the guard reserve a monotonically increasing nonzero process u64
  generation before acquisition. Never reuse, even on rollback. Reject
  exhaustion with Done/Bad_Config and a diagnostic. Keep one private
  main-thread slot with current generation, busy flag and pointer to a
  checked, zero-initialized, stable allocation containing Window, hooks,
  decision state and original allocator/context. Check allocation error
  and nil before initialization. Append Allocation to Failure for this
  error. Do not allocate retirement storage on the stop path. No map of
  expired owners. Bind a token before callbacks, publish it only on Pending.
  Progress checks zero/absent/mismatched generation first (Stale), then
  busy (Busy) before reading through the pointer. Hold busy across all
  callouts, drains and teardown, including run entry. Repeated close only
  hits window_stop's existing irreversible gate. No recursive advancement.
  After final return every copy is stale, including during a later run.
* Retain the complete caller context including allocator data, logger,
  callback code, raw user storage, config.title, optional injected Backend
  and its data at stable addresses through Done. Caller owns those borrows
  and must provide a durable allocator supporting free. Never keep pointers
  into temporary allocator storage or a returned stack frame. Restore the
  original context for hooks and frees, even on a later turn. Class installer
  identity and registered methods remain process-lifetime. Host must keep
  worker callback contexts alive independently through their last access.
  Window is opaque and borrowed only during permitted hooks. Never call
  session internals, cleanup, or controls on a saved Window after revocation.
  Guard legacy cleanup against bypass for retained sessions.
* Select appkit_backend when config.backend is nil. Tests inject the existing
  Fake through Config with its ledger and storage pinned. Native calls need
  an autorelease pool per entry/turn, with inner frame pools as today.
  Do not carry a pushed pool across API returns. Preserve explicit ownership
  of the renderer, block, window, view, delegates, timer and tracking area.
  Clear the borrowed wake_event after the loop and all command/drawable
  fields after each cycle. No borrowed frame target, event, descriptor or
  command survives its callback pool. Never send release or autorelease to
  a borrow. Host asynchronous storage must own any independent references
  it needs. Metal copies completion blocks, but raw capture addresses do
  not gain ownership. Block disposal must not dereference retired records.

### From startup to detach

Factor the startup and loop prefix of window_run_session through
window_unwind_begin for both drivers. The new path must branch before
window_drain_blocking, window_cleanup and run_session's unconditional free.
Preserve window_begin validation, acquisition order, init entry before
callout, window_go_live, loop begin/end and the shared stop gate. Invalid
budget/hooks/config, preflight refusal or failed allocation unwinds only
what was obtained, returns Done, no host calls. Failed native acquisition
rolls back its partial slot in ak_acquire. Stop, detach, close any acquired
open native window and release the recorded prefix in reverse. No host
retirement calls before init entry. After init entry, including rejection,
close inside init, front, metrics, wake or loop failure, always use the full
retained protocol. Host hooks must tolerate partially initialized host state.

In window_frame_cycle keep the saturation check before draw. For every
actual call_draw deliver exactly one disposition on the owner after commit
returns (true), or after frame_abandon on every noncommit exit (false).
Include draw rejection, close inside draw, defer, failed attach, stop after
attach and counter refusal. No disposition for skips before draw. Keep
dispatch depth and in_draw protection through disposition, prevent another
draw between the pair, record the outcome before calling out. No new
publication from disposition. It is bookkeeping even if stop already fired.
The candidate sequence can repeat on abandon. Pair by draw order and use
a unique host record per attempt. An abandoned command will never get a
GPU completion. Cancel the reservation without waiting or freeing memory
that a block disposer could still access. A committed handler can publish
before disposition, even inside frame_commit. Join both facts before reuse.
Never infer command identity from aggregate finished. Respect defer_frame's
existing requirement to defer before registration or encoding.

At first window_stop latch reason, disable callbacks, pause display,
invalidate timer and issue loop stop/wake at most once. Finish the current
dispatch and any disposition. After loop return at depth zero with no draw,
detach tracking and delegates, clear both native backlinks explicitly
(ak_detach alone leaves the view ivar), disable dirty/deferred retries,
clear frame deferral and hide an open window with orderOut after unbinding.
Reject late display, publication, input, health service and new submissions.
Do not front on this path. Record close_calls before invoking live.close
once with the still-owned Native and first reason under saved context and
depth guard. Native borrow ends there. No native window close by the host.
On return all host admission and publication must be revoked. No dependent
destruction yet. The immutable submitted value now initializes start(submitted).
An already natively closed window remains owned via setReleasedWhenClosed(false).

## Deadline, observations and errors

Accept 0 through DRAIN_DEADLINE_NS (5,000,000,000) inclusive, signed i64
nanoseconds. Reject other values before acquisition with Bad_Config. Capture
time.tick_now at the first stop before native quiesce. Use time.tick_since
from this same monotonic origin, never wall time or deadline addition.
After detach and notification perform at most 5000 sleeps plus one final
sample. Before each sleep recompute remaining time, clamp by delay to
1,000,000 ns, decrement a slot, and never sleep for zero. Expire at elapsed
>= budget, negative/regressing elapsed or exhausted slots (fail closed on
clock anomalies or interrupted sleeps). Zero budget samples immediately.
No waiting for host consent. Each progress call takes one sample with no
sleep. No loops over the number of commands, GPU wait, run-loop pump or
polling thread. No new wait budget on retries.

Use one acquire finished observation per decision against frozen submitted.
GPU callbacks only update stable Gpu_Stats. Exactly one callback per committed
command, release RMW finished last, no post-publication access, no callback
for abandon. Acquire equality covers prior writes via the RMW release
sequence. Host observers need their own equivalent synchronization.
Use checked u32 values 0..4294967295 with finished <= submitted. Reject
submission saturation before addition. Check before subtraction. During
publication completed/failed may lead finished, so avoid sums for the gate.
A single snapshot may be conservative. Equality suffices even on GPU error,
unlike Gpu_Snapshot.settled. Impossible counts, regression or inconsistent
final totals latch Submission with diagnostic and quarantine the owner
(Pending, no destruction). Compare final totals by checked subtraction.
Assume native and host contracts hold for liveness.

Poll published GPU errors after acquiring finished, including on the last
sample. Preserve the first failure, first reason and bounded 256-byte
diagnostic. At positive debt and expiry set timed_out and latch Drain_Timeout
if no previous failure. Use that sample even if a completion races the
decision. Avoid window_drain_timeout's second outstanding check. Return
Pending immediately without cleanup. Late GPU failure still appears in
gpu.failed and cannot overwrite timeout or earlier failure. A previously
published GPU failure wins if observed first. Snapshot result construction
must preserve observed failures in the owner, never return a transient
failure that disappears. Host deferral at zero is Pending without a new
timeout. Host reconciliation errors that prevent safe release require
continued deferral and host-side reporting. Never convert failure to consent.

At zero debt invoke reconcile once per turn with the original renderer and
snapshot. During positive debt internal sleeps take no host actions. A later
progress turn calls reconcile once even with positive debt for partial
work, ignoring consent until a fresh zero-debt call. The expiry rule above
applies to the initial run only. Progress always supplies expired=false and
preserves any earlier timeout. Reconciliation cannot
submit new work. Feed the sample and answer to step. Store next state before
acting on its effect. Hold retains everything. Release calls release exactly
once under busy/depth with renderer valid. Only after it returns and depth
is zero feed returned. Only Destroy permits final cleanup. Skip the already
sent close hook, close native once if still open, release Timer, Delegates,
View, Block, Renderer in order, clear session state and mark Closed. Copy
final Result before freeing. Drain outstanding call-scoped autoreleases
while their targets remain valid, invalidate the slot, free with the original
allocator and release the process guard last. Preserve busy or invalidate
the slot through every reentrant edge.

The bound limits Gekko's voluntary drain wait and operation count. It assumes
a returning loop, scheduler service, bounded OS calls, allocator, pool drains
and returning nonblocking host hooks. It cannot interrupt a blocked commit,
AppKit call, sleep overshoot or nonreturning callback. Missing completion,
permanent host refusal or abandoned scheduling retains one identifiable
owner and its guard indefinitely. The caller must keep the token and pins
and arrange future owner turns. There is no safe forced reclamation.

## Executable contract and evidence handoff

The proof starts after detach and host revocation. Retirement.start records
frozen submissions as an upper bound. The portable representation uses
u8 phase Waiting/Releasing/Done = 0/1/2, u32 debt, bool timed, and effect
Hold/Release/Destroy = 0/1/2. Event is Sample(remaining, expired, ready)
or Returned. The latter is the driver's acknowledgement of a completed
dependent release. A sample larger than the stored debt is ignored by step.
The adapter must also report the impossible observation as described above.
Production must use the returned state, timed bit and effects for real
control flow, including waiting at positive debt and host deferral. Use delay
for the sleep cap. Only the owner calls step. A callback never runs it.

Lean 4.36.0 core, no external imports. The executable dependencies are
step, nextState and effect. initial and preservation establish Covers by
induction over honest samples and nonincreasing actual outstanding work.
safe uses those assumptions and release_gate/destroy_gate to exclude either
effect with live work. release_gate requires explicit zero and consent,
destroy_gate requires the release acknowledgement. account and history
induct over emitted effects, giving once for any list. sticky, expiry,
deferral, stale, terminal and bounded_delay cover the individual branches.
conditional_liveness applies after any finite history if callbacks eventually
publish, a scheduled owner observes zero and receives consent, and release
returns. The two events then suffice. This assumes actual execution of
authorized effects. The proof does not establish native ordering, atomic
semantics, allocator behavior, elapsed OS time or equivalence to Odin.

The command node runs python3 -B .riela/workflows/window-retirement/verify.py
--prove with the local .raven/raven built by mise run build:raven. Require
the positive theorem audit and Quint 0.35.0 typecheck, complete command
statuses and .raven/window-retirement-prove.log. Review before implementation.
The three inputs are hash-stamped. Never repair a downstream discrepancy by
changing them outside a fresh design and proof cycle.

For controls, evaluate Retirement.vector with the pinned Lean compiler on a
private copy of the audited source plus a small evaluation driver under
Raven home. Generate the same input tuples independently for the Odin
production step. Use p=0..2, d and n from 0,1,2,4294967294,4294967295,
t/op/late/ready each 0 or 1. op=0 means Sample, 1 means Returned. Compare
all four numeric output columns and require exactly 1200 distinct input
tuples, including unreachable defensive cases. Exercise delay at zero,
equality, one ns either side, the cap, max budget and slot exhaustion.

Quint starts live after init. close abstracts completed quiescence,
revocation and start. enter/finish split concurrent callback lifetimes,
with finish argument 1 for an error. Two commands suffice to overlap
handlers, observe partial debt and race expiry. Replay init then each op
and arg only. Independently maintain the environment counters and previous
columns, call start on first close, step on sample and returned including
inapplicable events. Decode sample bit 0 as expiry, bit 1 as consent.
Map decision phase to stage by adding one after close. Derive fx and count
release/destroy from actual effects. Compare every column on every row,
reject malformed or missing columns, never initialize from expected state.
Use relative imports and the pinned Raven ITF reader. Require the 100
traces of length bound 60, seed 12345 with invariant safe. Exercise lateTest
and hostTest as directed witnesses too, including reachable ITF replay and
a deliberately corrupted observable that must fail on the intended row.
This is bounded simulation. Startup, native effects, token checks and
physical callback storage need separate integration coverage.

### Implementation and independent tests

* Follow verify.py for both -o:none and -o:speed with -vet, allocation
  checks, serialized window tests and the separate decision tests. Keep
  existing tests and proof inputs unchanged. Check direct Darwin imports
  on the portable sources and compiler dependency closure for replay and
  consumer. Consumer must include window and retirement without test imports.
* Use Fake.loop_script, front_script, complete_on_commit, fake_complete,
  held callbacks and an injected monotonic clock/sleeper to check zero,
  exact expiry, exhausted slots, delayed error, failure precedence, never
  completing across many turns then deliberate discharge, both orders of
  host and GPU completion, deferral with no submissions, stop inside draw,
  repeated candidate sequence, partial startup at every slot and rejected
  init. Check every hook and release in an ordered ledger, original context,
  allocator failure and balance, wrong thread, stale copies across reuse,
  recursive calls from all hooks and nested ordinary/resident admission.
  Check counters at maximum and actual concurrent last-access publication.
* consumer/main.odin imports the real public window API. Use a bounded
  native macOS run under MTL_DEBUG_LAYER=1 with activate=false, no input
  injection or application activation. For a focus-neutral smoke, request
  close in init before ak_front makes a key window. Force deferral, verify
  gpu.ready and a real device retain/release through the dependent release
  hook, then a second successful run after final destruction. Exercise
  committed work and late callbacks via the public injected Fake path in
  the consumer as well. Cap progress attempts, fail nonzero on discrepancy
  and print RETIREMENT_CONSUMER_OK alone only after all checks.
* controls.py receives a private evidence directory. Preserve originals,
  isolate mutations in copies, run clean, mutated and restored builds with
  identical assertions. Mutate the real teardown gate to bypass host debt
  and suppress late completion accounting separately. Require the specific
  assertion for each. A hang, build failure, crash, missing log or unrelated
  assertion fails the control. Keep timeout and failed-allocation controls,
  trace paths, commands, complete logs and exit statuses. Print
  RETIREMENT_CONTROLS_OK alone only on full success. Document actual
  results in implementation.md and tests.md and inspect the complete
  .raven/window-retirement-verify.log on retries. No check is implied by
  this plan.
