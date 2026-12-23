# Native backing scale for external capture tests

Failed proof gates and rejected design reviews go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design and its proofs, which pass the proof gate and independent design review again.

Base 8662156. Read AGENTS.md and apply odin-coding, odin-package-design,
raven-lean and raven-quint. Work exclusively under window/fixture.
Inspect window/{appkit,backend,frame,types,session}.odin, window tests and
gputest for ownership and host conventions. No edits to production window,
existing tests, vendors, tools or workflows. No dependency additions, Git
writes, networking, arbitrary filesystem access or changes to display settings.
Use hashed checkout scratch, Raven home for evidence and relative paths in reports.

A consumer needs to compare externally captured pixels of its own real macOS
window at 1x and 2x. It currently tries to resize the MetalKit drawable
directly. The window backing factor, view and actual presented dimensions
can disagree after a move or layout. Gekko must own native view operations.
The consumer owns content, screenshot and assertions. No app-specific logic.

Design a small test-only opt-in fixture on top of the public window API.
Accept a live borrowed native window handle or safe public window reference.
Do not require the caller to invoke MetalKit, Objective-C or touch a layer.
Never affect other windows or persist settings. Prefer an attached display
of the requested scale. Distinguish actual display backing from any transient
test override. No private API in production or simulated capture. Document
unsupported configurations and fail closed for unavailable requests. No
resampling images, fabricated frame success, unconditional pass or skip.
Use a bounded main-thread protocol across callbacks, no blocking waits.
Validate finite, positive dimensions, requested scale, revision freshness,
actual presentation, and consistent logical and pixel sizes. Handle repeated
stale samples, cancellation, close, timeout, partial setup and restoration.
Use no stale raw pointers beyond the supplied lifetime. Verify restoration
before handing back control. Document concrete use by a downstream smoke
test including evidence required before claiming dual-scale coverage.

Read verify.py. Derive a Lean model for readiness and restore invariants
and compare executable Lean vectors to production decisions. Model the
lifecycle including failure with Quint, invariant safe, replay/ comparing
real production decisions and effects on every step. Include directed
non-vacuity tests and adversarial inputs. Separate model and native claims.

Implement consumer/ as an independent real macOS window client. Require
live presented evidence at the actual native scale, an attempted transition
to the other scale, and restored presentation. If unavailable, verify explicit
non-success, report missing scale separately and demonstrate recovery. Never
claim the missing scale as tested. Print a separate result for each requested
scale with observed dimensions, status and frame counters. Print the single
FIXTURE_CONSUMER_OK marker specified by verify.py with real presentation
count only on success. Validate both builds. No test on a real user window.
Implement controls.py accepting one empty evidence directory. Mutate
production readiness, restore and stale checks separately in isolated copies.
Require clean pass, exact intended rejection (not compile failure, crash or
timeout), restored pass and unchanged inputs. Print FIXTURE_CONTROLS_OK
once on success. Review logs and artifacts. Consumer protocol success with
one unavailable scale does not satisfy downstream dual-scale acceptance.
