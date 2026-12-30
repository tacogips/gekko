# Bounded retirement of native windows

Failed proof gates and rejected design reviews go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design and its proofs, which pass the proof gate and independent design review again.

Use odin-coding, odin-package-design, raven-lean and raven-quint. Start
from 8fb9f78. Read window/{session,appkit,backend,frame,resident_driver}.odin
and all related hook contracts, lifecycle.qnt and tests. A real editor
embedding multiple decoded movies must return from close when native GPU
completion is late. Its painter, command observers and texture loans can
still depend on the renderer even after the window frame counters agree.
The current window_drain_blocking keeps sleeping past the deadline.
window_cleanup calls a void hook and releases the renderer. run_session
frees Window. A caller's timeout cannot fix those ownership edges.

## Required behavior

Provide a usable, opt-in public window API for retained asynchronous
shutdown. Keep existing synchronous and resident callers working. No
editor, codec or application policy in Gekko. No extra dependencies,
network, git operations, paths outside Raven home for artifacts or
modification of existing tests, controls, proof inputs or workflows.

Bound the return path using a monotonic deadline. Stop admissions,
display, input, publication and service safely before returning control.
On expiry preserve sticky failure and all objects reachable by late
callbacks. Return a noncopyable owner or equivalent checked handle.
Expose bounded owner-thread progress after the run loop returns. Allow
the host to reconcile command dispositions, settle frame and painter
debt and release renderer-dependent resources with a valid renderer.
Support host deferral even when all GPU callbacks already ran. No early
renderer teardown, free or autorelease of borrowed targets. Define
close notification, revocation, dependent release and final destruction
order, including late error, never-completing work, startup rollback,
wrong thread, stale/repeated handles, reentrancy and repeated close.
Avoid unbounded loops, forced GPU waits, background polling and global
leaks. State precise caller requirements, including pinning user data,
allocator and callback lifetimes, blocked native calls and never-returning
host callbacks. Do not claim unconditional OS progress. Do not allow
unsafe reuse of renderer, platform globals or app state during retirement.

## Verification

Astra writes window/retirement/design.md, proofs/Retirement.lean and
lifetime.qnt first. Include exact public call signatures and a lifecycle
example. Prove safety, at most once release and conditional liveness
against explicit assumptions. Model timeout, concurrent callbacks,
deferral and discharge with reachable interleavings and invariant safe.
No sorry or extra axioms. Neon reviews the contract and proofs before
implementation. Reject design-only facades with no production call path.

Ember may implement only in window/, keeping the portable decision package
in window/retirement. Integrate these decisions into the actual session.
The separate test step may add tests only. Document implementation.md
and tests.md in window/retirement. Inspect verify.py. Both builds must
exercise the real window package as well as the decision package.
Use the existing deterministic backend for injected orderings and missing
completion. Supply a standalone consumer/main.odin exercising the actual
public API and a bounded macOS native close under Metal validation.
No browser, synthetic desktop input or stealing focus. Prove the renderer
remains usable until host release, verify late callbacks and a second
run after complete retirement. Exit nonzero on discrepancies and print
RETIREMENT_CONSUMER_OK on its own line only after success.

Supply replay/main.odin for Raven, using relative imports to step the
same production decisions against 100 traces and compare every outcome.
controls.py receives a private evidence directory. Validate reachable
directed traces, corrupted replay failure, independent Lean/Odin vectors
and targeted mutations for premature renderer release and missing late
completion. Run clean, mutated and restored builds with full logs. Only
an intended assertion failure counts. Preserve timeouts and allocation
failure controls. Print RETIREMENT_CONTROLS_OK on its own line only on
success. Inspect "$(bin/raven home)/window-retirement-verify.log" on retries. Final
Neon review covers all changes since 8fb9f78, including production use,
lifetime proofs, evidence and missing obligations.
