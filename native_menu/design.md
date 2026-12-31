# Native menu builder design

`native_menu` builds an AppKit `NSMenu` from plain `Row` descriptors (`title`, `tag`, `enabled`, `checked`, `separator`, `key_equivalent`) with a caller-supplied Objective-C `target` and action `selector`.

## Scope and package boundary

- `native_menu` is a standalone leaf package with no imports of `window`, `metal`, `ui`, `overlay`, `popup`, or `status_item`.
- Portable data types and selector checks live in `types.odin`. The macOS AppKit implementation lives in `menu_darwin.odin`.
- All native calls require the main thread.

## Menu semantics

- `autoenablesItems` is set to `false` so every row's explicit `enabled` flag is honored without AppKit overriding it.
- Non-separator rows carry their UTF-8 `title`, `tag`, `enabled`, `checked` (`NSControlStateValueOn = 1` / `Off = 0`), `key_equivalent`, `target`, and `selector`.
- `target` may be `nil` when the caller relies on the Cocoa responder chain or a host delegate that intercepts command selectors; `selector` may be empty when no action is needed. Embedded NUL bytes in `selector` are rejected with `.Invalid_Argument`.

## Ownership

- `build` returns an owned `+1` `Menu` handle. Internal temporaries (`NSString` titles, key equivalents, and the local `+1` reference to each `NSMenuItem` after `addItem:`) are released before `build` returns, inside a local autorelease pool.
- `destroy` clears action and target on every item, releases the `NSMenu`, and zeroes the handle.
- `autorelease` hands `+1` ownership to the caller's active Objective-C autorelease pool and zeroes the handle, matching Objective-C methods that must return an autoreleased `NSMenu *`.
- Any failure during `build` unwinds and releases the partial menu and all temporaries before returning `.Native_Failure`.
