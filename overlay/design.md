# Overlay panel design

`overlay` provides a lightweight, borderless, non-activating `NSPanel` for presenting premultiplied BGRA8 pixels at caller-chosen screen coordinates and window levels without owning an `NSApplication` run loop.

## Scope and package boundary

- `overlay` does not import `window`, `metal`, `ui`, `text`, or `scene_paint`. Hosts render pixels elsewhere (for example with `scene_paint.capture`) and hand an `Image` slice to `present`.
- Portable coordinate and display-matching math lives in `coords.odin`. The macOS AppKit / CoreGraphics / QuartzCore backend lives in `overlay_darwin.odin`.
- All native operations are main-thread only and work both inside a foreign `[NSApp run]` loop and without a running loop.

## Coordinate system

- All public rectangles and points use logical screen points with origin at the **top-left of the primary screen** (`NSScreen.screens[0]`, never `mainScreen`), with `y` increasing downwards.
- Cocoa uses the bottom-left of `NSScreen.screens[0]` with `y` increasing upwards.
- `from_cocoa(rect, primary_height)` computes `y = primary_height - (rect.y + rect.h)` and is its own inverse (`to_cocoa`).
- Secondary displays positioned above or to the left of the primary display have negative `y` or negative `x` coordinates in this system.
- `screen_at(x, y)` returns the display whose frame contains `(x, y)`, or the nearest display when `(x, y)` lies on a boundary or outside all displays.

## Native panel properties

- Subclass `GekkoOverlayPanel : NSPanel` overrides `canBecomeKeyWindow` and `canBecomeMainWindow` to return `false`, and overrides `constrainFrameRect:toScreen:` to return the requested frame unchanged so caller-placed frames are not shifted at screen edges or on secondary displays.
- Created with `NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel`, `releasedWhenClosed = false`, `hidesOnDeactivate = false`, `opaque = false`, clear background color, `hasShadow = false`, `ignoresMouseEvents = false`, `acceptsMouseMovedEvents = true`, `worksWhenModal = true`.
- Collection behavior includes `CanJoinAllSpaces | IgnoresCycle | FullScreenAuxiliary`.
- Subclass `GekkoOverlayView : NSView` is layer-backed (`wantsLayer = true`), non-opaque, refuses first responder (`acceptsFirstResponder = false`), accepts first mouse (`acceptsFirstMouse: = true`), holds an `NSTrackingArea` (`MouseMoved | ActiveAlways | InVisibleRect`), and forwards `mouseDown:`, `mouseMoved:`, and `scrollWheel:` to `Hooks` in view-local top-left coordinates.

## Pixel ownership and teardown

- `present` validates `frame` and `image` (including row stride and integer bounds), copies the caller's BGRA8 premultiplied pixels into a CoreFoundation-owned `CFData` wrapped by a `CGImage` (`PremultipliedFirst | ByteOrder32Little`), installs it on the view's `CALayer` inside a `CATransaction` with actions disabled, and releases any previous `CGImage`.
- `Overlay` allocates its internal `State` on the heap so the native view's non-retaining ivar pointer stays at a stable address.
- On `destroy`, the view's ivar is cleared first so stale native references cannot reach freed memory, tracking area and layer contents are cleared, the panel is ordered out and detached from its content view, every native object is released, and `State` is freed.
- Any failure during `init` unwinds all already-acquired objects and leaves the handle zeroed. Any failure during `present` leaves the previously presented image intact.
- `set_unattended(o, true)` keeps the native panel ordered out during `present` while still validating inputs, copying pixels, and updating frame, level, and layer contents; `is_visible(o)` queries the panel's visibility. This supports automated tests and unattended harnesses without showing windows on screen.
