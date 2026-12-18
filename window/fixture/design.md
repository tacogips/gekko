# Native backing scale for capture tests

## Scope and dependency direction

A test host using macOS AppKit, Metal and Odin dev-2026-12 can temporarily
place its own live Gekko window on an attached display. Only genuine display
backing is supported. There is no override mode. Never set drawableSize,
contentsScale, display modes, defaults or private selectors. Leave view
autoresizing, delegates, layer and presentation ownership with window.
The consumer supplies drawing, external capture and pixel assertions.

Follow window/demo's hook pattern and gputest's stable, checked owner.
Keep the Darwin adapter in fixture, importing window and toolchain bindings.
Use a small value-only decision package under fixture (policy) shared with
replay, so the latter can link without AppKit, Metal or a window loop. Only
replay imports vendor/raven/quint-odin. No dependency on gputest, shipping
imports of fixture or changes to existing packages. Keep native procedures
and fault injection package-private. The external consumer must compile
without window test files or native view calls.

## Proposed public contract

Caller supplies a stable zeroed Fixture per transaction, never copied or
reused while bound. All calls take ^Fixture first. Operations return a Report
by value with phase, status, original outcome/cause, cleanup outcome,
requested scale, source (Display or None), observed screen ID, backing,
point and texture dimensions, revision, sequence, presented time, GPU
snapshot and verified flag. Missing observations have an explicit validity
bit. A request outcome survives cleanup, including failed cleanup.

* begin(f, w: ^window.Window, scale: int) starts from a live, visible,
  quiescent window outside draw after first layout. Use a later main-loop
  turn if init precedes publication. Validate before changing anything.
* observe_draw(f, w, frame: window.Frame) runs once at the end of a
  successful draw before returning true. No subsequent deferral or encoding
  failure is allowed by this host contract. Never move during draw.
* poll(f, w) advances on main-loop turns outside drawing. Ready grants a
  bounded capture interval on the requested display. Continue polling,
  including during capture. finish(f, w) revalidates the held observation
  and starts restore. cancel(f, w) abandons capture and starts rollback.
* close(f, w) runs in Hooks.close before the borrow expires, even on failed
  startup. It terminates delivery and releases remaining resources. A
  terminal report can be read by value without the window.

Use the public native_window, native_view, current_metrics, gpu_snapshot
and request_display accessors. Treat Window as opaque. Validate main thread
before mutable access, self identity, single active lease (window.run already
serializes sessions), same window, live generation and non-reentrancy before
native access. Use checked generation increments. Reject nil, copies,
wrong thread/window, expired callbacks, busy calls and wrong phase with
Owner, Thread, Busy or Phase and no effects. Match a supplied live borrow
on every call. Never dereference an identity token. The host guarantees
liveness through close, serial dispatch, no concurrent moves or resizing,
and cancels its tick source before leaving close. Invalidate the lease,
drop identities and reject late operations before touching native objects.
No stored Frame, pass, command buffer, screen pointer or escaping closure
over the host. Use fixed storage, no per-frame heap allocation. Balance
every explicit retain on all exits, including abort. A main-loop timer
installed by a fixture helper for the consumer must have a stable context,
a checked creation path, invalidation and block release. Timer creation
failure before begin owns no move. Avoid callbacks into released storage.

## Native transaction

1. Snapshot original screen number, full NSWindow frame in desktop points,
   content bounds, automatic sizing state, backing and pixel tuple, published
   revision and submitted count. Require a settled GPU, live matching view
   and window, ordinary standalone visible window fully on one display,
   unchanged auto sizing and consistent native/published values. Reject
   minimized, full-screen, detached, spanning, ambiguous mirrored, manually
   scaled or unsupported geometry. Require finite frame coordinates and
   extents, including computed placement edges. Invalid scale or dimensions
   give Invalid, unsupported environment gives Unsupported. Neither opens
   a lease. Retry unsettled initial layout only under a host deadline.
2. Prefer the current screen when it matches. Otherwise enumerate NSScreen
   on the main thread, choose a matching backing factor with visibleFrame
   large enough for the entire window, center at integral origin using
   desktop coordinates and move only this window without animation or size
   change. Save rollback responsibility **before** the setter, guard
   synchronous callbacks and verify by readback on later turns. No suitable
   screen gives Unavailable and a no-move recovery presentation. A setter
   failure or partial setup gives Setup and immediate rollback. A screen
   disappearing after selection is a fault, never an unavailable success.
3. Request display and return to the loop. window/backend.odin checks the
   current pass attachment against the drawable texture but tolerates
   one pixel of drift. Require exact equality here. During draw obtain the
   current drawable from this view, match its texture to frame.pass color
   attachment zero, verify dimensions and record a single retained drawable
   with copied metrics, sequence and transaction/leg identity. Use only
   public drawable presentedTime on later polls, requiring a finite positive
   value for that specific new drawable, initially unpresented. Require a
   settled failure-free gpu_snapshot with submitted = finished = completed
   = candidate sequence. window/session.odin assigns sequence before
   submission and may reuse it after abandon. Invalidate superseded or
   abandoned candidates, never transfer proof across draws. Missing support
   for presentation evidence fails closed. Neither draw entry, present
   scheduling nor completion alone establishes presentation. Release the
   drawable promptly after evidence, replacement, timeout or cancellation.
4. Resample the live screen identity, NSWindow and screen factors, view
   bounds, backing conversion, drawable size and current_metrics. Match
   the draw tuple and revision, target placement, auto sizing and visibility.
   These checks and identity consistency define coherent. A pending GPU
   or zero presentation time consumes wall time without repeatedly charging
   the same in-flight candidate. A resolved mismatch consumes one attempt
   and requests a new draw. No stale sample may restart a budget. Hold
   content stable after Ready. Invalidate capture on intervening redraw,
   move, resize, lost visibility, failure or expired hold. Check again on
   finish before accepting capture.
5. Restore the saved full frame if a move was attempted. Discard outstanding
   evidence and fence off all prior submissions on every leg change.
   Request a fresh draw even for a no-op, cancellation or unavailable
   display. Require original screen, frame including origin and size,
   view state, logical dimensions, backing and exact pixels plus independent
   presentation. Only then report Restored and relinquish the lease normally.
   Keep cancellation, timeout, setup, unavailable and fault distinct from
   Complete. A restoration fault or exhaustion gives Restore_Failed with
   verified=false. Attempt synchronous best-effort frame undo while safe,
   release and require host shutdown on unverified cleanup. During early
   close no further draw is guaranteed. Undo only on a still-attached live
   window if safe, release regardless and return Closed/unverified. Never
   claim a successful restore from setter return or disappearance.

Bound each seek and restore to three resolved samples and five seconds of
monotonic time each, with a separate ten-second hold limit. Use a periodic
main-thread tick (for example 20 ms) independent of draw delivery. Check
deadline before accepting evidence. Include an overall host watchdog for
startup and shutdown. No nested loops, sleeps, synchronous GPU waits or
busy polling. Cancellation during restore cannot reset its deadline.

## Numeric and executable contract

Use exact integral point axes in 1..8192, scale exactly 1 or 2 and integer
pixel axes in 1..16384. Check f64 finiteness, range and integrality before
conversion, rejecting NaN, infinities, signed zero, negatives, fractions
and out-of-range values. Check native unsigned extents before narrowing.
Compute products in u64 after validation. Require exact per-axis equality,
including unchanged original point dimensions on both legs. No epsilon,
truncation, ratio rounding or image scaling. This deliberately excludes
fractional layouts even when window.pixel_extent would accept them.

Use positive u64 published revisions and u32 submitted sequences, no
wrapping or subtraction. At leg entry take baseRev from the latest published
tuple and floorSeq at least the latest submitted/observed sequence. Reject
regression below the highest observed revision, or a different tuple at
equal revision. Set changed when the required tuple differs from the
leg-entry publication. Then revision must strictly advance. Same geometry
may keep the revision as in window/window_test.odin, but every accepted
sequence must strictly advance. Raise high-water marks after comparison
even on rejected resolved samples. Fail if progress requires overflow.
Take fresh publication and sequence fences before undo, including after
partial setup. Never reset them to the original pre-move counters.

proofs/Fixture.lean uses Lean core, exact Nat after decoding and Bool
observations. axis and fresh feed ready, which feeds restored with saved
dimensions, scale and frameEqual (original screen, frame and view state).
ready_spec, stale_rejected, bounded, restore_spec, original_pixels and
reachable depend on these executable definitions. Native coherence,
presentation attribution, frame equality, input decoding, high-water mark
maintenance and Odin compilation remain test obligations. No generated
bindings or extraction claim.

In the production transition, compare the sample to the previous high-water
marks before updating them. Pass the leg-entry revision to Lean's counterpart
in Odin as baseRev. Include the separate lastRev check in coherent, requiring
the same published tuple at equal revision. For example, after seeing 1x
at revision 2 during a seek to 2x from revision 1, a new sequence reporting
2x at revision 2 still fails. The third attempt can succeed at revision 3.
Mirror conflictingRevisionTest in the policy tests so this check is exercised
independently of the scalar oracle.

Use lean --run window/fixture/proofs/Fixture.lean as the differential
oracle inside controls.py. Each space-delimited row contains Sample in
declaration order, frameEqual, fresh, ready, restored (bits 0/1), saved
tuple (2,320,180) fixed. Require all 42 unique inputs, both verdicts,
strict parsing and exact matching against the same production procedures
used by the transition. Feed only inputs to Odin. Compare by key and
reject missing, extra or duplicate rows. Test f64 decoding separately.

scale.qnt abstracts one transaction at original 1x, 3 by 2 points, initial
revision and sequence 1. For this slice each sample carries the observed
publication and sequence, with no unseen intervening publications or
submissions. lastScale tracks the latest publication. coherent includes
remaining tuple and identity checks. shown includes the settled GPU witness.
original means exact saved native state. applied represents setup result
after any attempted move. Effect codes describe ordered adapter obligations
as listed in the model, with partial setup recording moved even on failure.
Timeout and fault events abstract the clock and native failures. A new
action after terminal state constructs a fresh owner. The model excludes
raw pointers, platform scheduling and capture. It checks safety, without
assuming callback fairness or proving eventual display.

## Evidence and downstream handoff

The Riela prove step runs the local .raven/raven Lean audit and Quint check
through verify.py and stamps unchanged design inputs. On retry inspect
.raven/window-fixture-prove.log. The later verify gate repeats those checks.
Preserve full logs, exit codes and artifact paths under .raven, including
.raven/window-fixture-verify.log. Reject incomplete runs. Follow AGENTS.md
for hashed scratch and private temporary environment. Planned checks include

* Run the directed Quint runs and matching Odin scenarios. Replay safe
  for 100 traces of length 60 with seed 12345 using replay/ and the pinned
  Raven typed ITF driver. Decode exact fields and ranges. Drive production
  policy from act alone and compare before, every field of s, status and
  effect at initialization and every step. Record actual adapter operation
  order in fault tests. Preserve failing ITF and seed.
* Exercise both directions, no move, repeated stale revisions/sequences,
  wrong pixels on each axis, changed screen or origin, invalid numbers,
  maxima, missing presentation, GPU failure, abandoned draw, timeout with
  no draws, cancellation in each phase, partial move, early close, wrong
  owner/thread, reentry, allocation failures and balanced teardown.
* controls.py takes one empty evidence directory. Hash inputs before and
  after. In isolated copies require clean differential pass, three separate
  single-site mutations (pixel equality, saved frame equality, strict
  sequence freshness), then restored pass. Pin the exact expected mismatch
  keys and diagnostic for each mutation. Reject unrelated differences,
  surviving mutants, build errors, crashes or timeout. Log every command
  and exit and print FIXTURE_CONTROLS_OK once only after all checks.
* Check Darwin imports and consumer dependency closure requiring fixture
  and window without window tests. Run fixture and serialized window tests
  plus independent consumer at -vet -o:none and -o:speed with Metal
  validation per verify.py. Treat native and model evidence separately.

consumer/ opens a disposable ordinary 320 by 180 point window via window.run.
Install ticks in init, encode deterministic content in draw, forward the
frame and close hook, and use the first settled publication to request
its actual scale. Require Ready, finish and verified restoration. Start a
second transaction for the other scale. Require the same round trip or
explicit Unavailable with fresh verified recovery. Print one record per
request with requested and actual factors, source, observed points and
pixels, status, revision, sequence, submitted/finished/completed/failed
counts and restoration result. Identify missing coverage separately.
After orderly close, successful window result and settled GPU, print
`FIXTURE_CONSUMER_OK presented=N restored=1` exactly once with N counting
distinct witnessed presentations only. All other failures exit nonzero.

For the downstream smoke test replace the deterministic draw with the
consumer's own stable scene. At each Ready capture that window's content
externally at native resolution, retain the original image, dimensions,
window/display identity and frame report, run consumer assertions and
finish before the hold expires. Discard invalidated captures. Require both
real 320×180 and 640×360 content images for this example, matching reports,
successful assertions and verified restores. A one-scale protocol pass
leaves dual-scale acceptance outstanding.
