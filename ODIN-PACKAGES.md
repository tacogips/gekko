# Gekko package decisions

## Platform selection

Only macOS ships today. Select native files with Odin target constraints.
Keep the public package paths stable across future Windows and Linux builds.
The window backend owns native events, presentation and platform lifetime.
The gpu package exposes borrowed rendering operations. Keep the Metal
implementation and native handles inside Gekko. Applications must not
call methods on a backend handle or branch on its concrete representation.
Use direct target-specific bindings for the hot path. Do not add virtual
dispatch to every draw or implement unsupported targets as no-ops.

Keep layout, input decisions and scene ordering independent of native
frameworks. The macOS backend is responsible for device creation, imports
and completion fences. New backends must establish the same ownership
contract and pass the replay, lifetime and readback checks.

## Current backend

Keep ui and metal independently usable. The scene owner handles layout,
input, ordering and hit testing. The renderer owns the Metal device, queue
and pipeline. The bridge converts the committed scene into caller-owned
draw storage. Keep that conversion out of ui. Window owns drawable
acquisition and presentation on the macOS path.

Do not share a mutable command buffer across owners without a lifetime
contract. Keep scene storage stable through conversion. Preserve ordered,
contiguous batches and clip boundaries. Wait for GPU completion before
reusing storage the GPU still reads. Test retained device references and
failure cleanup in the renderer. Verify offscreen pixels and frame timings
after altering the handoff.

The portable `text_index` package owns strict UTF-8 validation and the UTF-8/UTF-16
index table. Its scalar API offers allocation-free counts and conversions for
one-off offsets. Use checked counts for UTF-8 byte intervals that must reject
malformed input or a cut through a scalar. It imports no Apple frameworks. The `ime` and `pasteboard` packages
use it directly. The `text` package aliases its public declarations and owns Core
Text measurement, caret stops and Metal encoding. The paths dependency reported for text comes from
text/interleave_test.odin. Keep this cross-renderer test. A test-only
import alone does not justify moving the rendering code.

Use `ime.command_key` as the source for Command character decisions.
A read of `charactersIgnoringModifiers` needs a `// plain key: <reason>` marker.

The `text_panes` package owns native view identity, focus, composition
handover and visible geometry for several editing areas. It uses the gate
in `ime` and has no dependency on the window, UI, bridge, accessibility,
pasteboard or text-field packages. The host keeps the group at a stable
address, arranges service after callbacks and destroys the group before
releasing the root view.

Run `mise run verify:packages` to check package boundaries. For individual checks use the following commands.

```sh
deps=.agents/skills/odin-package-design/scripts/deps.py
mise exec -- python "$deps" ui --forbid metal --forbid window
mise exec -- python "$deps" metal --forbid ui --forbid window
mise exec -- python "$deps" bridge --require ui --require metal
mise exec -- python "$deps" window --require metal --forbid bridge
```

## Drawing values

`paths.rrect_commands` builds a rounded rectangle in the existing path command
language. The portable `color` package owns `Hsla` and its conversion to straight
RGBA and imports only `core:math`.

## Spawn attributes

`spawn_attrs` is a Darwin-only leaf that owns one checked posix_spawnattr_t. It imports no
framework and no other Gekko package, so a headless adapter can use it without pulling in the
window, text or GPU code. It starts no process: launch, file actions, environment, PID and reaping
stay with the caller.

## Platform boundary

Gekko is a general-purpose UI framework. The public layer owns the
mechanisms for scene construction, layout, invalidation, input routing,
text and window lifetime. Keep the renderer and all native GPU operations
behind that layer. A new application must be able to use Gekko directly.

For example, the framework routes a pointer event and identifies the
target. A toolkit interprets the drag as a text selection. An application
decides what the selection means for a document. Keep controls, document
state and product commands outside Gekko. Never import a consumer package
for a demo or test. Frozen test inputs may be used as independent oracles.

Use `gpu` for application overlays on borrowed frames. Validate the command,
target and pixel size before opening a pass. Validate painters and the full
draw list before encoding. Under the same autorelease pool, end each opened
pass once, including on partial failure. The caller must discard a partially
encoded command. Only the window owner submits and presents it. The borrowed
handle aliases allow existing Gekko painters to share one encoder without
wrappers or allocations. Keep native descriptor, viewport, scissor and
completion calls inside Gekko.

The atlas package owns sprite textures, uploads and ordered draw submission.
Applications supply placements and eviction decisions. Run `mise run test:atlas`
for Lean, Quint and native GPU checks. For A/B tests, `bench/atlas/prepare.py DEST`
reconstructs the pinned single-draw reference package in a disposable directory.
`bench/atlas/diagnose.py STAGE` instruments a private STAGE/vendor/gekko/atlas
copy for draw, upload, binding and scissor counts. Never time an instrumented build.

Use quad_store for persistent ordered batches of rectangles. It owns the
instance buffer and validates draw ranges. The caller owns clipping, ordering,
cache invalidation and submission. Run `mise run test:quad_store` to check the
upload and draw contracts against the Lean and Quint models and GPU readback.

Use gputest only in tests, replay tools and benchmarks. It owns the offscreen
fixture, submission lifecycle, timestamps and completed pixel readback.
Keep each fixture and resource at a stable address until release. Run
`mise run test:gputest` for the lifecycle model, proofs and native checks.
Its image helpers (render, read back, compare, describe) return RGBA bytes and
text, so consumers need no readback code of their own. Use `gputest/frame` for
a windowless Clear frame with a private color target and optional RGBA capture.

Rectangle and segment arithmetic lives in ui/areas.odin, which imports only
base:intrinsics and accepts the consumer's own float rectangle types. Panel
records live in shapes, which never imports ui. Run
`mise run verify:draw-helpers`.

The `surface` package uses `gpu` and `metal` to composite a borrowed target into
an open frame. Its portable `surface/placement` package imports only `core:math`
and decides edge snapping, clip intersection and whether to scale the source.
The Lean row driver and offscreen tests exercise the same placement procedures.

The region_blur package depends only on gpu, metal and surface. Putting it
in scene_paint would force text, bridge and window on every consumer. The
host retires each draw ticket after its command completed, failed or was
abandoned. The package registers no completion callback: Metal may run
handlers on abandoned commands, so a handler could write into a freed owner.
Its ticket ledger (region_blur/lifetime) and integer plan are free of
platform imports so replay and proofs drive the production code.

The image_codec package is bounded image probe, decode and encode over ImageIO
and CoreGraphics. It never imports gpu, metal, window or images, so a headless
worker can use it. Everything decided from the bytes alone (framing, limits,
size plan, PNG stream check) lives in image_codec/container, which imports no
Apple framework. image_codec/texture is the only bridge to a Metal texture. It
looks framework keys up with dlsym, so it can be linked beside packages that
still declare them. Run `mise run verify:image-codec`.

`image_codec/svg` adds AppKit vector rasterization and returns the same owned
codec image. The portable `image_codec/svg/markup` package validates the input,
bounds and expands document-local references, checks inline PNG and JPEG
containers, and bounds pattern work. Its `inspect` report is also available
through `image_codec/svg`. The native decoder checks the embedded rasters
before passing the rewritten drawing to AppKit. Neither package imports GPU,
window, UI or text code. The raster codec has no dependency on SVG or AppKit.
Run `mise run verify:svg-image` and `mise run verify:nested-svg`.

The popup package imports only core:math and depends on no other Gekko package.
It does not use ui or window: hosts without a ui.Window also need it, and its
rectangles are f64. Hosts keep key codes and map window pointer events with an
explicit switch. Run `mise run verify:popup` for its proofs, model replay,
tests and mutation controls.

The text_field package is the one small editable field over ime: editing
commands, clipboard, undo, painted-layout geometry and the slot that owns a
view. It depends on ime, text and pasteboard, never on window or ui. Adding
it to ime would force the pasteboard and a history on editors that keep their
own storage; those use only the ime route, selector table and range helpers.
Colour and glyphs stay in the host. Run `mise run verify:text-field`.

The accessibility/press package holds the press decision and queue and imports
nothing, so accessibility/replay can replay its model without AppKit. No file of
a public package, tests included, may import the Raven runner: Odin compiles the
test files of imported packages in a consumer's `odin test`, and a consumer with
its own copy would get a duplicate package. Keep model replays in `main`
packages. Run `mise run verify:consumer-gaps`.

The portable accessibility/nodes package owns canvas slots, coordinate
transforms, visible sibling order and the action queue. The AppKit accessibility
package owns native identities and notifications and preserves NSTextInputClient
conformance without importing ime.

The window package owns AppKit pinch and secondary and middle mouse dispatch,
cursor decisions, and application and restoration of native cursor shapes. It
copies cursor regions in top-left logical points into the window. Docked side
views and replacement sessions share the window package and its renderer API.

text.Font resolves one Core Text font for many lines, and text.fit breaks plain
text with it. image_codec takes a caller-given orientation through
`Options.orientation = .Given`.
