# Composited macOS window backgrounds

Failed proof gates and rejected design reviews go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design and its proofs, which pass the proof gate and independent design review again.

Use Odin coding and package design, Raven Lean and Quint skills. Base
8fb9f78. Inspect window/{types,session,appkit,backend,classes,resident,
resident_driver,frame}.odin, scene_paint/paint.odin, metal/renderer.odin,
window tests, scene_paint/consumer and the pinned AppKit and MetalKit
bindings. Never modify the submodules, workflow, old tests or evidence.
No new dependencies, git operations, network or hardcoded paths. Build
outputs belong in Raven home.

## Goal and boundary

A resident dashboard must allow the desktop to show through its background
with native behind-window blur and transparent titlebar while keeping
foreground text and controls sharp and fully legible. Match the observable
behavior of ai-usage-gauge at 0e525d6, crates/ai-usage-app/src/ui/mod.rs
(WindowBackgroundAppearance::Blurred, appears_transparent=true).
The library must be useful to any client. No dashboard, menu, color theme
or application policy in Gekko. Supply a documented generic Odin API.
The caller chooses the surface and titlebar, provides straight RGBA clear
and scene colors and receives the effective appearance. Never ask a caller
to configure an NSWindow, view, shader, renderer or layer directly.

Keep existing opaque windows unchanged by default. Allow an explicitly
transparent surface and a blurred material. Do not fake transparency by
reducing whole-window alpha, CPU compositing, screenshots or copying GPU
frames. Preserve an alpha channel through the actual Metal view, its
layer, window background and AppKit hierarchy. Reuse scene_paint's
premultiplied clear exactly once. Treat reduced transparency, unsupported
material and allocation failures explicitly with testable safe behavior.
Do not change user accessibility settings. Keep the titlebar controls,
first responder, IME, hit testing, tracking, resizing, display-scale and
drawable refresh, hide/show, close, reopen, sleep/wake and teardown valid.
No per-frame creation of effect views. Preserve direct and resident callers,
including custom text classes. Avoid conflicts with separately designed
window retirement by keeping appearance wiring in target-specific helpers.
No changes to command submission, renderer retirement or global activation.

## Design and evidence

Write design.md, proofs/Backdrop.lean and appearance.qnt under
window/backdrop. Model ownership of every view through partial setup,
unwind, close and reuse. Prove actual release and appearance invariants,
including how alpha of content over a clear color stays bounded. Specify
rounding, supported inputs, effective appearance and invalidation.
Use invariant safe, reachable transitions and directed failure witnesses.
No sorry or extra axioms. Neon reviews all three inputs before coding.

Implementation may change window/ production files only. Keep portable
decisions in window/backdrop, used by the actual backend. Tests may add
test files under window/ only. Document implementation.md and tests.md
under window/backdrop. Include a public consumer/main.odin exercising real
Gekko windows and scene_paint and a relative-import replay/main.odin
stepping the production decisions against all 100 traces. No fabricated
results. Only the verify command runs tests. Read verify.py first.

Use bounded native sessions under Metal validation with opaque, transparent
and blurred modes. Check real hierarchy, effective properties, alpha-bearing
scene and opaque foreground readback, non-interception of actual content
hit tests and resident close/reopen. Use only controlled test-owned windows.
No desktop recording, screen capture permissions, synthetic desktop input
or forced activation. Prove compositing of test-owned layers over dark and
light content where possible. Distinguish offscreen alpha readback from
actual window-server compositing. Document outstanding on-device checks
including physical display changes and sleep/wake. Never call them passed
without evidence. Print the following exact line only after all five
observations succeed, otherwise exit nonzero.

    BACKDROP_CONSUMER_OK opaque=1 transparent=1 blurred=1 resumed=1 hit=1

controls.py receives a fresh evidence directory. Check 1x and 2x, failure
injection and balanced release, independent Lean/Odin vectors, rejection
of a corrupted replay, and targeted mutations of alpha handling and view
ownership. Require a passing original, the expected failure at the target
assertion, and a passing restored original. Timeouts and build errors
are failures. Keep logs. Print BACKDROP_CONTROLS_OK alone only on success.
Inspect "$(bin/raven home)/window-backdrop-verify.log" on retries. Neon reviews code
and actual evidence against the baseline and the design.
