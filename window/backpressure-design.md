# Host-deferred window frames

Design for Gekko 1aec62e, Odin dev-2026-12, macOS AppKit and Metal. The editor can give up a frame immediately when completion slots are full or its layout no longer matches the drawable. The host owns the next wakeup. No changes to Hooks, Config, Frame, the backend interface or existing callers.

## Host contract

Add `window.defer_frame(w: ^Window) -> bool` alongside `request_display`. On the main thread, as the first decision in the current window's draw hook, check capacity and geometry before reserving completion-dependent resources, attaching any completion handler, creating an encoder or encoding work.

```odin
if slots_full || stale_extent {
    return window.defer_frame(w)
}
// Attach host completions and encode normally.
```

An accepted request returns true, including repeats during that draw. Return immediately and discard all borrowed frame references. An abandoned command buffer will never deliver a completion. The host must arrange a later main-thread `request_display(w)` when its completion timer sees capacity or layout becomes ready, including when no GPU work is outstanding. Never request another display on every failed attempt.

Reject nil, inactive, stopped and wrong-callback requests with false and no mutation. The caller must supply a valid window and obey main-thread affinity. The borrowed Metal buffer is exposed directly. Window can enforce callback scope and ordering of its own attachment, but cannot detect arbitrary host encoders or registered handlers. Calling after either is a host contract violation. Command buffer status alone cannot validate this.

## Minimal state and ordering

In `types.odin` add a zero-initialized draw-hook depth and a three-state deferral field (None, Requested, Waiting) on Window. Keep these separate from `deferred_display`, which coalesces reentrant invalidation. No allocation, sleep, GPU wait, new timer or change to teardown draining.

In `session.odin`, record the current positive dispatch depth immediately around `call_draw` and clear it immediately on return. Accept deferral only when deliverable, in draw and at exactly that recorded depth. Set Requested without calling the backend. Checking `in_draw` alone admits resize during resampling. Checking a fixed depth would reject a real draw nested inside another dispatch. A nested input hook cannot defer the outer draw.

Keep validation, bounded resampling, saturation checks, dirty consumption and provisional `sequence = submitted + 1` unchanged. Capture and clear Requested before any post-hook callout. Resolve in this order.

| Draw result | Action for the final acquired frame | Outcome |
| --- | --- | --- |
| false, even with a request | Abandon once, call existing failure path with Draw_Rejected, preserve first failure and stop gate | Failed |
| true and stopped | Abandon once, preserve stop reason | Abandoned |
| true and requested, still live | Restore dirty, enter Waiting, abandon once and return immediately | Skipped |
| true otherwise | Existing attach, stop recheck, checked increment and commit, including existing failure paths | Unchanged |

Earlier resamples each abandon their own acquisition. Use the existing backend abandon operation once for the host's frame. Never present, attach, commit, increment submitted or synthesize a completion on deferral. The next draw sees the same candidate sequence. Earlier committed work may finish independently. Only committed work contributes to drain.

## Dirty work and wakeups

Waiting means dirty work exists but is ineligible for drawing. While waiting, even an unsolicited view draw returns Idle before frame acquisition. Use the same eligibility check for dirty retries in `backend.odin`'s `ak_health_tick`, letting the existing else branch reset retry ticks. Always run `window_poll` so prior GPU failures still stop the session. Ordinary backend Skip, including native stale-size detection, retains its existing bounded retry behavior.

Deferring never calls `request_display` or sets `deferred_display`. On entry to Waiting, fold any queued same-cycle redraw into dirty and clear the queued display bit so `dispatch_end` cannot immediately reschedule the deferred attempt. A nested frame cycle still returns Idle. Preserve geometry staleness and all ordinary coalescing on nondeferred paths. A request during the attempted draw predates Waiting and cannot release it.

The next deliverable `window_request_display` clears Waiting even when already dirty, then uses normal dispatch coalescing. This includes explicit input and geometry invalidations using that path. No timer identity is needed. Clear deferral state at cleanup. Stop still gates all late requests and callbacks. Keep the existing depth unwind on every exit.

## Proof and replay plan

In `lifecycle.qnt`, model Waiting as a 0/1 column initialized to zero, carried by S, cur and pub, cleared on live invalidate and cleanup. Use a shared live, dirty, nonwaiting guard for skip and every draw action, including the submission bound. Add `draw_defer` to step. When eligible it sets Waiting, keeps dirty and emits only frame begin and draw (2048 + 4). Otherwise it stutters with zero effects. Finish alone never rearms. Waiting may persist through stopping and draining.

Include in `safe` that Waiting implies dirty, and every draw_defer has unchanged sub, fin, phase and failure with no commit or display. An effective defer must leave Waiting and dirty set. Retain the independent invariant that sub increases exactly on commit. The model describes separate completion steps and stable metrics.

In `replay/main.odin`, register the action, reset its probe switch in begin_step and call the public API from h_draw. Drive the real window_frame_cycle on Fake. Check acceptance, Skipped, one abandon and zero attaches for an effective defer, or Idle and no frame effects if ineligible. Determine eligibility from observed pre-state. Compare Waiting from Window on every row and add it to the negative column test. Preserve independent ledger deltas and GPU counters. Never populate observed state from expected trace values.

Require an actual replay reaching Live and dirty, then draw_defer, blocked draw_ok, invalidate and successful draw_ok. Check generated traces for this path or run a targeted Quint trace through the same runner if random coverage misses it. A passing sample count alone cannot establish coverage.

## Windowless acceptance tests

- On stable metrics defer twice across explicit wakes, then submit. Expect candidate sequences 1, 1, 1, one abandon per deferred attempt, zero early attaches, displays or commits, then one submission and one simulated GPU completion. Verify clean Idle and successful cleanup.
- With an earlier submission outstanding, defer, retire it, and verify continued blocking until invalidated. Exercise repeated view draws and health retry eligibility, GPU error polling, close while waiting and drain without phantom work.
- Exercise nil, outside draw, resize, nested input, repeated requests, nested frame entry and invalidation during draw. Check balanced depth, no leaked request and ordinary reentrant display coalescing. Retry with changed metrics and verify fresh sampling.
- Combine deferral with false and with close. Check exact outcomes, first failure, abandon count and single stop/wake. Retain normal success, rejection, attach failure, saturation and backend skip coverage.

## Baseline evidence

Foreground `mise run test:window` on 1aec62e exited 0. All 62 tests passed, the demo built, Lean and Quint checks passed and the local Raven runner replayed 100 traces with seed 12345. Complete log at `.raven/backpressure-design-baseline-18.log`. This verifies the baseline only. Repeat after implementation and retain the effective defer trace and complete log under `.raven`. Hardware smoke and editor adoption belong to the coordinator.
