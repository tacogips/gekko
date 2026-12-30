# Ordered projected textures and depth-tested connectors

Failed proof gates and rejected design reviews go to `design-revision` (gemini-4-neon on antigravity-agent, medium effort, no fallback), not back to `design`. It edits only the design and its proofs, which pass the proof gate and independent design review again.

Build a reusable low-level pass for macOS Metal with Odin dev-2026-12.
Read AGENTS.md, ODIN-PACKAGES.md, gpu/pass.odin, gpu/resources.odin, metal,
gputest, scene_paint and the pinned Raven sources. Use the Odin package
design skill. Work only under `projected/`. Put generated files in Raven
home. No edits to workflows, dependencies, existing renderer, git or
application sources. Never import an editor, web runtime or application
model. No extra dependency. Keep Metal types and shaders internal.

## Rendering contract

Accept already ordered textured planes and colored connector segments.
The caller supplies stable order, clip-space corners with depth and w,
UVs, opacity, pixel clip bounds and borrowed texture handles. Define
coordinate conventions, ownership and device identity precisely. Keep
camera, hit testing, documents, sorting and gestures in the caller.
Support a borrowed frame with one command buffer and color target from
Gekko gpu. No hidden submission, presentation, wait or CPU readback in
production. The frame owner can encode other passes before and after.
Do not leak viewport, scissor, load action or resource state across calls.

Preserve painter order for intersecting editable surfaces. Use perspective
correct UVs, premultiplied alpha and a documented depth coverage rule
for transparent margins and partial alpha. Depth-test connectors against
eligible visible coverage without connector depth writes. Preserve
connector ordering, near-plane clipping and offscreen scissor semantics.
Validate invalid inputs, texture aliases, stale tokens, unsupported formats,
overflow and empty frames before encoding. State error behavior for partial
encoding. Make every error observable by the frame owner.

Use reusable bounded instance and depth storage, direct mapped writes where
appropriate, no per-plane command buffers or warm per-plane allocations.
Track slots through acquire, encode, cancel, submit, completion and teardown.
Protect resources until actual GPU completion, including on resize, failure,
out-of-order retirement and stale or duplicate completion. Provide counters
for encoded draws, resource reuse, capacity, uploads and in-flight peak.
Do not claim speedups without a paired measurement. Neon owns performance
validation and optimization repairs. Ember owns the functional implementation.

## Evidence

Astra supplies design.md, proofs/Projected.lean and lifetime.qnt. Prove
nontrivial bounds and retirement safety corresponding to implementation
rules, specify finite and floating domains, and include executable vectors.
Model slot reuse, cancellation, resize and out-of-order callback hazards.
No sorry, invented axioms or disconnected toy invariants. Neon reviews
design, proofs and actual source dependencies before implementation.

Ember delivers production code, consumer/main.odin, replay/main.odin,
controls.py and implementation.md. A separate test step writes tests and
tests.md. The command gate runs Lean, Quint, the external consumer and
package tests in both modes, 100 replay traces and independent controls.
The external consumer must run on actual Metal under MTL_DEBUG_LAYER=1.
Use real command completion and compare readback with independent expected
pixels including overlapping planes in both orders, connector front/behind,
transparent edges, resize, perspective UVs, clipping and adjacent draws.
No skip or simulated success without a device. Assert resource counters
and zero unsafe reuses. Print PROJECTED_CONSUMER_OK on its own line only
after all checks and teardown succeed. Exit nonzero on failure.

controls.py receives a fresh directory. Check independent Lean vectors,
directed Quint witnesses, a corrupted replay rejected at the intended
field and a pixel oracle negative control. Require the original case to
pass, identify the exact mismatch under one targeted mutation, restore and
rerun. Keep complete logs and print PROJECTED_CONTROLS_OK only on success.
Read "$(bin/raven home)/projected-pass-verify.log" on retries. Neon checks actual
commands, evidence and all failure paths before explicit approval. Use
relative paths in committed reports. Keep review findings until addressed.
