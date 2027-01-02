# Gekko

Gekko is a GPU-accelerated UI framework for Odin. Use it directly to build
an application or as the foundation for a widget toolkit. The current
backend targets macOS with AppKit and Metal on Odin dev-2026-12.

## Framework boundary

- [`layout`](layout/design.md) measures rows, columns and leaves, distributes
  space and snaps edges to device pixels. Call `layout.update` with reusable
  scratch and result buffers. A failed update preserves the previous layout.
  Run `mise run test:layout` to check the implementation and its formal models.
- `ui` records a scene, resolves hits and routes focus and pointer capture.
  `window` owns the native event loop and presentation. `ime` connects
  platform text input to application state.
- [`status_item`](status_item/media/design.md) manages macOS menu bar items,
  paired 1× and 2× images, tooltips and menu actions. Hosts can poll for
  events or dispatch a callback. See the [accessory app](status_item/example/main.odin)
  and run `mise run test:status-item` to check the lifecycle and image updates.
- [`scene_paint`](scene_paint/design.md) draws a committed UI scene and its
  ordered, clipped text labels in one render pass. Window presentation and
  offscreen capture share the same rendering path. See the
  [consumer example](scene_paint/consumer/main.odin) and run
  `mise run test:scene-paint` to verify the painter headlessly (`mise run
  smoke:scene-paint` runs that headless check first, then opens the native window smoke and
  indexes it in `"$(bin/raven home)/scene-paint-smoke.log"`).
- `text_index` validates UTF-8 and maps UTF-8 byte offsets to UTF-16 units and back.
- `gpu`, `text`, `paths`, `shapes` and `images` provide drawing operations.
  The Metal implementation lives inside Gekko. Consumers should use
  Gekko operations on borrowed handles and leave native calls to Gekko.
- [`image_codec`](docs/migration/gekko-image-codec.md) probes, decodes and
  encodes images within stated limits, without Metal. See the
  [consumer example](image_codec/consumer/main.odin) and run
  `mise run verify:image-codec`.
- A toolkit can build reusable controls, editing surfaces and interaction
  policies on top. Applications choose their own components and data model.
  Neither a toolkit nor a specific application is required to use Gekko.

[GPUI](https://gpui.rs/) is the reference for the framework's scope.
The longer-term goal includes state-driven views and invalidation.
Today callers can build scenes explicitly. The examples below describe
the APIs available now.

## Metal renderer

The first package draws ordered, clipped RGBA rectangles through a Metal
render pass. It includes a resizable AppKit demo and offscreen readback tests.
The demo and tests use the same embedded Metal shader and encoder.

On a Mac with a Metal device, Xcode tools and mise, run the following from
the repository root.

```sh
git submodule update --init --recursive
mise install
mise run test:metal
"$(bin/raven home)/metal-demo"
```

The test task builds the demo without opening it and runs the CPU and GPU
tests. Run `bin/raven verify metal` to audit the Lean interval and paint-order
models. See [the renderer contract](metal/design.md).

## Scene and input

The `ui` package records clipped commands in paint order and routes
pointer capture and keyboard focus by window-local ID. See the
[scene contract](ui/design.md) and [ownership rules](ui/implementation.md).

Run `mise run test` to test the renderer and scene together. For separate
checks use `mise run test:ui` or `mise run verify:scene`. The optional
`mise run smoke:metal` opens a window and tests presentation, resizing
and shutdown on the local GPU.

## AppKit interaction and text

The [bridge](bridge/design.md) projects the committed scene into Metal
quads. Run `mise run smoke:bridge` for a native focus and drag check.
The demo sends events only to its own view and closes after GPU completion.

The [text package](text/design.md) shapes single lines with CoreText and
composites premultiplied glyph textures through Metal. Run `mise run test:text`
for layout, Unicode indexing and GPU readback checks.

For many lines in one font, keep a `text.Font` and use `line_init_font` and
`font_measure`. `text.fit` returns where a line must break, never inside a
grapheme cluster; the caller applies its own word rule to `space` and `after`.

```odin
font: text.Font
text.font_init(&font, "", 13) or_return
defer text.font_destroy(&font)
for at := 0; at < len(paragraph); {
	line := text.fit(paragraph[at:], &font, width) or_return
	cut := line.end if line.whole || line.space <= 0 else line.after
	// draw paragraph[at:][:cut]
	at += cut
}
```

## GPU design

Gekko targets the interactions and visual behavior needed by its clients.
Its Odin API and data layout can evolve independently of GPUI. The
[instanced Metal pass](metal/batching.md) streams visible quads in paint
order from a bounded array. [Run the paired benchmark](metal/batch-tests.md)
with `mise run bench:quads`.

Use [text.encode_composite](text/composite-design.md) for background quads
followed by text in one render pass. Run `mise run bench:composite` for the
paired workloads and see the [device checks](text/composite-tests.md).

## Metal video transfers

Run `mise run verify:copy-stalls` on a Mac with a Metal device. This check
also runs in `mise run test`. It compares direct imports and software uploads
using the same 1080p image. The task prints a Raven evidence directory.
Open its `verify.log` and follow the `Evidence` line to `summary.md` and
`report.json`. For a slow frame, compare the upload, wait and GPU times on
that frame. GPU work can overlap the wait. The check validates accounting
and image equality without a machine-specific latency threshold.

## Offscreen surfaces

Use [surface](surface/implementation.md) to render into a reusable color
target and composite it into a borrowed window pass. The caller owns
frame scheduling and decides when a target is safe to reuse. Gekko owns
allocation, encoding, submission of the producer and pixel probes.
Run `mise run test:surface` to verify geometry, lifetime and GPU readback.

To draw a target into an encoder the caller already opened, pass the
destination bounds and one to 32 clips in logical points.

```odin
open_frame := surface.Open_Frame{cmd, encoder, color_target, logical_size}
region := surface.Region{bounds = {12, 8, 40, 24}, clips = {{12, 8, 28, 24}}}
err := surface.composite_region(&compositor, &target, open_frame, region, done)
```

Pixels outside the clips keep their values. With a difference of at most one
pixel on each axis, the draw copies texels directly and repeats or omits the
last texel when needed. Other sizes use bilinear filtering with clamped edges.
Commit all source producers before drawing, and keep the source and the
completion's captured storage live until completion or confirmed abandonment.
Run `mise run verify:surface-region` for the placement proof and offscreen checks.

## Region blur

Use `region_blur` to frost a rounded region of content already rendered into
a `surface.Target`, for example behind a pane or modal. It is separate from
the window backdrop material, which never sees in-app pixels. The source
must be the offscreen target, not the drawable. Coordinates are device
pixels and `radius` is the Gaussian standard deviation.

```odin
source, _ := surface.source(&compositor, &target)
// after surface.composite, in the same command and pass:
ticket, err := region_blur.draw(&blurrer, source, cmd, pass, size, regions)
overlay := gpu.begin_preserving(cmd, pass, gpu.color_target(pass))
```

`draw` blends `m * blurred + (1 - m) * destination` in premultiplied channels,
so radius 0 with full opacity and no tint gives the source bytes. Retire each
ticket after its command completed, failed or was abandoned; `gpu.Latch`
supplies the completion block without importing Foundation. On `Encoding`,
abandon the command. See the
[consumer](region_blur/consumer/main.odin) and the
[design](docs/migration/gekko-region-blur.md). Run
`mise run verify:region-blur` for Lean, Quint replay, readback against a CPU
oracle and mutation controls. Presentation in a visible window is not tested.

## Popups

Use `popup` for anchored popups, menus and popovers. It decides where a popup
goes (`place`), which popup owns a press or key (`Owner`), and which menu row
is selected (`List`). It draws nothing and holds no strings. Keep one `Owner`
per window and route the content only the events a `Reply` does not consume.
Apply a reply in this order: restore focus, act on `chosen`, act on `target`,
then pass the event on. See `popup/consumer` for a nested menu and
`docs/migration/gekko-popup.md` for the rules. Run `mise run verify:popup`.
Draw the panel with `shapes.panel_records`, publish rows as
`accessibility.Element` with role `.Menu_Item` or `.Button`, and use
`ui.area_contains` and its neighbours for half-open rectangle arithmetic.

```odin
placed, ok := popup.place(trigger, {264, popup.list_height(SPEC, n)}, window_rect, {gap = 4, inset = 8, scale = scale})
menu, err := popup.open(&popups, {id = MENU, rect = placed.rect, focus = focus, claim_press = true})
```

A layer whose `outside` is `.Pass_Keep` stays open and lets an outside press
reach whatever is below it.

A popup read by VoiceOver is published as a `.Group` with its rows and `.Text`
elements naming it as `parent`. A parent must appear earlier in the same slice.

```odin
accessibility.publish(&bridge, generation, []accessibility.Element{
	{id = 1, name = "Chat", role = .Group, width = 300, height = 200, enabled = true},
	{id = 2, name = turn_text, role = .Text, parent = 1, x = 10, y = 10, width = 280, height = 40, enabled = true},
	{id = 3, name = "Copy", role = .Button, parent = 1, x = 10, y = 60, width = 60, height = 24, enabled = true},
})
```

### Canvas accessibility

Attach an `accessibility.Canvas` to the view's bridge, put named nodes under
stable IDs, and set the viewport and camera as the canvas scrolls or zooms.
Call `canvas_commit` with `settled = false` during a gesture and once with
`true` when it settles. Use a begin/end pass when the model changes to remove
nodes you no longer put. Keep the canvas at a stable address until detachment.

A bridge can share a view with an installed text input client. Register
`wake_on_press` to request a display or signal the host's waker, then drain
`next_press` and `canvas_next_action` when the host resumes. The wake callback
must return before the host calls the bridge or canvas API or closes the window.

## AppKit text input

The [IME adapter](ime/design.md) installs NSTextInputClient on a native
view subclass. Run `mise run test:ime` to exercise composition, native
selectors, UTF-16 conversion and model replay.

### Several text panes in one window

For multiple editing areas, create a `text_panes.Group` on a normal window
view and enable `window.allow_text_subviews`. Each pane has its own native
view and input context. Attach an IME session or text-field slot to that
view, pass visible rectangles to `place`, and use `focus` to move the
keyboard. Select commit or cancel when opening each pane. A wake callback
schedules `service` after the current callback, and the pane's `closed`
callback is the point to detach and release its editor.

The [text-pane design](docs/migration/gekko-text-panes.md) describes the host
wiring and the offscreen checks in `mise run verify:text-panes`.

`List` moves by a page with `Page_Up` and `Page_Down`; paging never wraps.

## Overlay panels and native menus in another application's run loop

[`overlay`](overlay/design.md) shows caller-rendered BGRA pixels in a borderless
panel that never takes focus, at any screen position and window level. It needs no
Gekko window or run loop, so a process whose `NSApplication` loop belongs to a
framework, such as an input method, can use it. For a panel with Gekko's own
rendering and events use `utility_panel` in `window.Config` instead.
[`native_menu`](native_menu/design.md) builds an `NSMenu` from plain rows for a
host that hands the menu to AppKit itself. For a menu bar item use `status_item`.
Run `mise run test:overlay` and `mise run test:native-menu`.

## Native window

The [window package](window/design.md) hosts a MetalKit view with
on-demand drawing and GPU completion tracking. `min_width` and `min_height` in
`window.Config` limit how small the user can make it. Run `mise run test:window`
for windowless checks and `mise run smoke:window` to open, exercise and
close the demo in an interactive macOS session.

Use `window.set_title(native, title)` to change a borrowed window's title on
the main thread once host state is available for synchronous display callbacks.
Use `window.focus_content(native)` to make the content view first responder
without bringing the window forward. Both work on unordered windows.
Use `window.request_focus` to bring an eligible live window forward.

For a menu bar app, use [`window.run_resident`](window/resident.odin)
on the main thread after creating the accessory application. The turn
callback pumps the app's event source with a positive wait. It can open
one window, close it and open another without removing the status item.
Keep each window's hook context alive through its `Ended` notification.
During `Draining`, the window is unavailable while pending work finishes.

See the [external consumer](tests/resident_window/consumer/main.odin)
and run `mise run verify:resident-window` for the native lifecycle tests,
Lean checks and Quint replay.

### Close requests

Set `Hooks.close_request` to decide whether the user may close a window or
quit the application. Without it, nothing changes. The hook answers
`.Refuse`, `.Allow` or `.Defer` for the close button, `performClose:`,
`perform_close` (use it for your own Command-W) and application quit
(`request_quit`, Command-Q, Quit in the Dock).

- Call `perform_close`, `request_quit` and `complete_close` on the main
  thread. On another thread `complete_close` returns false and does nothing.
- Answer every deferred request with `complete_close(id, allow)`. There is no
  timeout. Repeated clicks do not ask again while a request is open. An id is
  dead once its window stopped, so a late answer does nothing.
- **Allow means the text is safe now.** An allowed quit ends the process: the
  `close` hook does not run, and `complete_close` or `request_quit` may never
  return. Save first. To leave through normal teardown instead, call
  `request_close(w)` inside the hook: the quit is refused and `close` runs.
- A quit asks windows in the order they went live. One refusal cancels it. It
  is refused outright while a question, sheet or modal window is open; so is
  a close of a window with a sheet. End your own sheet before allowing.
- A logout or restart interrupted by a deferred quit has to be started again.
- Do not set your own `NSApplication` delegate while the hook is used:
  startup fails with `Failure.Delegate` and leaves your delegate in place.
- `request_close` is programmatic teardown and never asks.

See the [unsaved-text example](tests/close_request/consumer/main.odin) and run
`mise run verify:close-request`. It never shows a window, and simulates sheets
and modal windows.

### Visibility

Set `Hooks.visibility` to hear when a window stops being seen. It reports
`.Visible`, `.Covered` (on screen, but nothing can be seen) and `.Hidden`
(ordered out, minimised, or the application is hidden), only on change, only
while Live, never after stop and never inside another hook. A window is
assumed Visible until a sample says otherwise. Covered is told after two health
ticks in a row. Samples for visibility notifications are only taken when the
hook is set. Unattended windows ignore this hook. With a popup, call
`popup.interrupt(&owner, .Hide)` on `.Hidden` and do nothing on `.Covered`.
`window/keys.odin` names the macOS virtual key codes
(`window.KEY_ESCAPE`); a code is a key position, not the letter typed.

See the [menu example](tests/draw_helpers/consumer/main.odin) and run
`mise run verify:draw-helpers`. It shows a window without activating the
application.

### Full screen

Read `window.full_screen(w)` for the AppKit state (`.No`, `.Entering`,
`.Yes`, or `.Leaving`). `Hooks.full_screen` reports changes from the green button,
menu commands, and requests. `window.request_full_screen` accepts `.Enter`,
`.Leave`, or `.Toggle`. An accepted request runs on a later turn. Additional
requests return `.Busy` during a pending request or animation. If AppKit
declines, or does not start the change within 30 health ticks, the hook receives
`failed = true`. Closing cancels the request and preserves the last state
through the close hook.

Entry requires a live, visible, resizable window that AppKit allows to enter
full screen. Unattended, nonactivating, and utility panel windows return
`.Unavailable`. In a key hook, after handling any open selection or popover:

```odin
if key.kind == .Down && key.key_code == window.KEY_ESCAPE && window.full_screen(w) == .Yes {
	return window.request_full_screen(w, .Leave) == .Accepted
}
```

### Pinch, additional mouse buttons and cursor shapes

Set `Hooks.pinch` for the phase, incremental magnification, modifiers and
position of a pinch. Multiply zoom by `1 + change` after clamping or rejecting
changes at or below `-1`. Set `Hooks.button` for secondary and middle press,
drag and release. `Hooks.pointer` continues to receive primary button events
and pointer movement. An installer that supplies its own responder method
retains that method.

Use `set_cursor_regions` after layout or scrolling to copy up to 64 regions in
top-left logical points. The last matching region wins. Use `set_cursor` for
an override and clear it with `nil` when the interaction ends. Set shapes
from the resize hook or later. `current_cursor` reports the window's
decision, including in unattended runs. For unattended input, use
`send_synthetic_pinch` and `send_synthetic_button` to target one window.

### Recorded focus and scripted keys

On the main thread, use `window.focus_state(w)` to read a copy of the recorded focus
and `window.key_lost(w)` to distinguish loss of the key window from a change of
responder inside it. Windowless host tests can set both facts with
`window.focus_seed(w, key, responder)` without notifying a hook or requesting a redraw.

`window.send_synthetic_key` accepts an optional repeat flag for key-down.
`window.send_synthetic_key_equivalent` sends a key-down to the bound view's
`performKeyEquivalent:` and reports whether the view accepted it. Set
`fall_through = true` to send the same event to `keyDown:` when declined.

### Current visibility, reduce motion and the frame clock

`window.current_visibility(w)` samples what can be seen right now.
`!= .Visible` means do not draw or animate. It is `.Hidden` for a nil, closed
or unattended window, and unlike the hook it does not debounce `.Covered`.

`window.reduced_motion(w)` is the system's *Reduce motion* setting, and
`Hooks.reduce_motion` tells a change. It reads true when unknown and in
unattended windows.

`Hooks.frame_tick` with `window.frame_clock_start` gives one call per display
frame, on the main thread, following the window from display to display.
The hook answers true to get another frame. No tick arrives while the window
is hidden, covered or minimised, or after `frame_clock_pause`,
`frame_clock_stop` or close. Paused and hidden time does not count, and one
tick adds at most 100 ms. **The clock needs macOS 14, and
`frame_clock_start` returns false when it cannot run: show the end state at
once then.**

See the [glide example](tests/motion/consumer/main.odin) and run
`mise run verify:motion` (no window) and `mise run smoke:motion` (shows one). The full contract is in
[docs/migration/gekko-motion.md](docs/migration/gekko-motion.md).

## Native dialogs

App-modal dialogs in a Regular process preserve its activation state. An inactive Accessory app asks for activation when presenting a dialog.

## Native file sheet

The sheet accepts up to `file_sheet.MAX_EXTENSIONS` (64) bare file extensions.

`dialogs/file_sheet` attaches one nonblocking single-file chooser to a
window as a sheet. It is main-thread only, never runs a nested loop,
never waits and never activates the application. The application owns
every policy: the title, message and prompt text, the allowed
extensions, what a chosen path means, and whether it may still act on
it. A path grants no authority. The package imports neither `window`
nor any graphics package, and `window` does not import it.

```odin
number, ok := window.native_window_number(w) // sample now, never cache
req, reason, started := file_sheet.begin(number, file_sheet.Options{
	title = "Import", prompt = "Import", extensions = {"pdf", "epub"},
})
```

`begin` borrows its strings and the extension slice until it returns;
the package copies what it keeps. An empty extension list is
unrestricted. Each extension is a nonempty bare ASCII alphanumeric
suffix (no dot, separator, space or wildcard); one bad entry rejects the
whole list (`.Invalid`) before any native object exists, never falling
back to a wider filter. A parent that already has a request or a
sheet is `.Busy`, a missing or closing parent or a worker thread is
`.Unavailable`, and exhausted storage is `.Allocation`. A failed `begin`
leaves no request and nothing behind. Different parents are independent.

Poll on ordinary main-loop ticks, drawing or not, with a byte slice you
own (`file_sheet.MAX_PATH` bytes always suffice):

```odin
status, n := file_sheet.poll(req, buf[:])
```

`.Pending` keeps waiting. `.Chosen` wrote exactly `n` bytes (no
terminator) that you keep for as long as you like; a slice that is too
short consumes the result as `.Failed` and writes nothing. `.Cancelled`
and `.Failed` carry no bytes. A terminal result is delivered once; the
handle is then `.Stale`. A worker thread gets `.Unavailable` and
consumes nothing. Re-check that you may still act (the window, the
document, the user's intent) before using a path, then forget the handle.

Teardown order. On revocation, and in the window's close hook before you
release the window or application state, call `file_sheet.cancel(req)`
and then forget the handle. `cancel` consumes the handle immediately,
ends the matching sheet at most once and releases the panel without
waiting for any callback; no later `poll` is needed. The package also
observes the parent's close itself and revokes even an unread choice, so
a closed window never delivers a path. A completion that arrives late,
twice or for a discarded request resolves no record. Never pump a nested
loop or wait for completion.

Run `mise run verify:file-sheet` for the state tests, Lean and Quint
replay against the production state procedures, the production host on
the real main thread against a controlled presenter with the real
Objective-C block ABI, the isolated [consumer](tests/file_sheet/consumer/main.odin)
and negative controls. These tests show no window, start no
application, open no picker and touch no user file. What stays
unautomated, by design and disclosed: the real `NSOpenPanel` sheet
presentation, visual filtering by extension, and the timing of a system
dismissal. Check those by hand in an interactive macOS session.

## Metal vector paths

The [paths package](paths/design.md) fills and strokes line segments,
quadratic and cubic curves. It supports nonzero and even-odd fills,
dash patterns, caps, joins and rectangular clipping. The fragment shader
evaluates 16 coverage samples per pixel from edge lists grouped by band.

Initialize a painter with `painter_init` and call `prepare` when geometry,
style or the target changes. Reuse each prepared path across draws with
different clips and colors. Use `emit_paths` inside an existing single-sample
BGRA8Unorm pass with the full viewport. Rebind your pipeline after visible
draws. Use `encode_paths` for a separate clear-and-store pass. The caller
commits and presents the command buffer. Release prepared paths with
`prepared_destroy`, then the painter with `painter_destroy`.

Run `mise run test:paths` on a Metal-capable Mac for the Raven proof audit,
geometry tests and offscreen comparisons with a CPU reference.

### Filled triangles

`ui.add_triangle` submits a solid fill in the current frame. Vertices use absolute
logical view coordinates, with the origin at the top left. Colors use straight RGBA.
For a canvas embedded at `(x, y)`, add that origin to each vertex and use the
clip stack to restrict painting:

```odin
ui.begin_frame(&window, {0, 0, width, height})
ui.push_clip(&window, {x, y, canvas_width, canvas_height})
ui.add_triangle(&window, {x + 4, y + 4}, {x + 40, y + 4},
                {x + 4, y + 40}, {1, 0, 0, 1})
ui.pop_clip(&window)
scene, err := ui.commit_frame(&window)
```

Check the returned frame errors in production. Fills paint in submission order;
labels paint afterward. Degenerate triangles produce no paint. A triangle can be
accepted into a scene but rejected at capture or draw if its coordinates cannot be
represented safely for that target extent.

### Prewarming the Import dialog

After creating the shared AppKit application, call `file_sheet.prewarm()` on
the main thread while the app is idle. It synchronously builds one panel without
showing it or changing focus. A second call reuses the waiting panel. The next
request that reaches panel setup takes ownership of it.
`file_sheet.discard_prewarmed()` releases a panel the host no longer needs.

### BMP, AVIF and SVG

Empty `image_codec.Options.formats` still selects PNG, JPEG, WebP, GIF and TIFF.
Opt in to BMP or single-image AVIF explicitly, or use
`image_codec.KNOWN_FORMATS` for all supported raster formats. The decoder checks
the container and dimensions before ImageIO and refuses raster output whose
pixels exceed the configured limits.

Use `image_codec/svg.decode` with a required output box for self-contained SVG.
It fits the drawing proportionally inside the box and returns a codec image
released with `image_codec.destroy`. The SVG reader accepts a strict subset of
XML and SVG, including common shapes, text, gradients, clips and document-local
references, including nested `use`, inline base64 PNG and JPEG pictures, and
pattern paints such as Matplotlib hatches. It refuses external references,
scripts and filters. The encoded input is limited to 4 MiB, 20,000 elements,
64 levels and 256 attributes per element. Expansion is capped at 100,000
references, 100,000 elements, 16 MiB of markup and 160 levels. The drawing
can contain at most 256 pictures and 8,388,608 picture pixels, including
copies, and 100,000 units of pattern work. `image_codec/svg.inspect` returns
the counts or the reason and location of a refusal, including reference
cycles. Call `decode` on a worker for interactive use.

### Font weights

Pass `weight = .Regular`, `.Medium`, `.Semibold` or `.Bold` to `text.font_init`
or `text.line_init`. An empty family uses the interface font. A named family
uses the nearest upright weight Core Text resolves within that family.
`Font.weight` and `Line.weight` expose the resolved weight. A
`scene_paint.Label` or `text_field.Layout_Spec` accepts the same requests.
Synthetic bold from `text.Emphasis` changes only the ink and can be combined
with a font weight.

### Rounded quads between fills and text

Use the renderer, command buffer and pass borrowed from the window frame.
Before opening the pass, produce records with `shapes.panel_records`, upload
them with `shapes.upload` and validate text with `text.validate_draws`.
Open one encoder with `gpu.begin_clear`. In paint order, emit square fills
with `gpu.emit_quads`, restore the full viewport and clip with
`gpu.restore_full` before each rounded span, emit the span with
`shapes.emit`, and draw text with `text.emit_draws`. End the pass with
`gpu.end_overlay`. Keep one shapes painter per frame in flight, since an
upload replaces the records that earlier GPU work may still be reading.

The bootstrap task builds the pinned CLI at `bin/raven`. Run
`mise exec -- raven home` to locate the checkout's output and
`mise exec -- raven verify --list` to list models, proofs, bindings and
replays. Run them with `mise run verify:formal`.

For a checkout with old output links, run `bin/raven builds unlink` once.
