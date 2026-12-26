# Drawing and window helpers

Status: implemented in Gekko for slice `gekko-draw-helpers`, base `686fc80`. Consumer adoption has not started.
"Must" marks a requirement. Consumers read for this: Emaki `f707e219`, Bukko `b299628`. They do not change in this slice.

Working prototypes of every part are in the shared notes directory of this run, under `gekko-draw-helpers/prototype`
(`edits.patch` holds the changes to existing files). They compile and pass. [Design evidence](#design-evidence) says
what was measured. If the notes are gone, this document is enough on its own.

| Part | Owner | New package? |
| --- | --- | --- |
| Rectangle and segment arithmetic | `ui/areas.odin` | no |
| Rounded panel with border and shadow | `shapes/panel.odin`, one more shader case | no |
| Visibility hook | `window/visibility.odin` | no |
| Key code names | `window/keys.odin` | no |
| Accessibility roles for popup rows | `accessibility`, existing files | no |
| Offscreen images for tests | `gputest/image.odin` | no |

## Current gap

| Fact | Evidence |
| --- | --- |
| `gpu.Rect` (`{x, y, width, height}`, f64) has no hit test, intersection or split. | `metal/geometry.odin:10` |
| `ui` has a half-open test and a clip intersection, but only for its own f32 `Rect` and `Clip`. | `ui/geometry.odin:98`, `ui/geometry.odin:120` |
| `popup.contains` is half-open, for `popup.Rect` only. | `popup/place.odin:109` |
| No segment clipping and no "area outside a hole" anywhere. | search of `ui`, `metal`, `shapes`, `popup` |
| `shapes` can fill and border a rounded rectangle, but each caller builds the 96-byte records. It has no shadow. | `shapes/shapes.odin:41`, `shapes/README.md` |
| `region_blur` paints only frosted content, never a border or shadow. | `docs/migration/gekko-popup.md`, section 11 |
| `Hooks` has no visibility entry. Gekko samples occlusion only for its own backdrop. | `window/types.odin:152`, `window/backdrop_darwin.odin:332`, `window/session.odin:387` |
| `popup.interrupt(.Hide)` exists and nothing can call it. | `popup/owner.odin:192` |
| No key names. The demo and the popup example define their own. | `window/demo/main.odin:45`, `popup/consumer/main.odin:14` |
| Every accessibility element is a check box: the role is a literal, the value is always a number, and there is no selection. At most 16. | `accessibility/element_darwin.odin` (`element_role`, `element_value`), `accessibility/bridge_darwin.odin:35` |
| `gputest` returns raw BGRA bytes. It has no pixel lookup, comparison or report. | `gputest/command.odin:410` |

### Do two real callers need it?

| Item | Callers today | Decision |
| --- | --- | --- |
| Half-open hit test | 10 in Bukko, 6 in Emaki | build |
| Intersection | at least 12 in Emaki, 5 in Bukko | build |
| Inset, and one hole | `modal_outside`; four hand-made frames | build |
| Several holes | `host_clips`, called at two places | build |
| Segment against a rectangle | one copy in each repository | build |
| Panel fill and border | Bukko popover, connections, direction menu, canvas cards; Emaki bento cards and tooltips | build |
| Panel shadow | only Bukko `canvas_view/paint.odin:236` `card_surface`, used five times | build. This is the weakest case: one function, five uses. |
| Visibility | Bukko reader builds its own observers; two Emaki journeys poll; popups in two Bukko windows want it | build |
| Key names | about 15 files | build |
| Popup row roles | **no consumer uses `gekko/accessibility` today.** Three Bukko row lists need it: direction menu, connections, preferences | build, because the slice asks for it |
| Image helpers | about 17 test files | build |
| Integer rectangles, closed hit tests, quad push helpers, interval clipping (`space/connector.odin`) | few, or different on purpose | **dropped** |

## User journey

1. A user opens a menu. It has a rounded edge, a one-pixel border and a soft shadow, and looks the same at 1x and 2x.
2. A press exactly on the shared edge of two rows hits one row, never both and never neither.
3. The user minimises the window or hides the application. The menu is gone when the window returns.
4. Another window covers the application. The menu stays, but the host may pause animation.
5. A VoiceOver user hears each row as a menu item, with its selected and dimmed state.
6. A developer whose drawing changed reads "12 pixels differ inside [3, 5, 9, 6]; worst 40 at [4, 5]: got ..., want ...".

## Invariants

1. A half-open area holds its left and top edge and not its right and bottom edge.
2. An empty area holds nothing, meets nothing and outputs nothing. NaN in any edge makes an area empty.
3. A point is in `area_intersect(a, b)` exactly when it is in both.
4. The pieces of `area_outside` cover the area without the hole exactly once.
5. A panel's outer edges lie on device pixels, and its border is a whole number of device pixels, at least one.
6. The shadow never shows through its own panel.
7. With a nil `Hooks.visibility`, no sample is taken and every existing behavior stays the same.
8. The host hears only changes, never before Live, never after stop, and never inside another hook.
9. No new code activates the application or a window.
10. `gputest` stays test only.

## Package boundaries

- `ui` stays portable. `ui/areas.odin` imports only `base:intrinsics`.
- `shapes` gains an import of `../metal` in `panel.odin`; it already has one in `shapes.odin`. It must not import `ui`.
- `window` gains no dependency. `visibility.odin` and `keys.odin` import nothing. `tests/close_request/check.py` copies
  only `window`, `metal`, the Quint reader and its own directory, so a new import would break it.
- `gputest` imports only `core:fmt`, `core:math` and `../gpu` in the new file. Its gate rejects native types in exported
  signatures.
- `popup` is untouched. `popup/check.py` pins its files, and its `contains` is already correct.
- Colors, radii, shadow sizes and labels always come from the caller. There are no presets.

## Public API

### `ui/areas.odin`

The procedures accept any struct with float fields shaped `{x0, y0, x1, y1}`, `{left, top, width, height}`,
`{x, y, width, height}` or `{x, y, w, h}`. So no consumer has to convert its own rectangle type.

```odin
area_empty    :: proc "contextless" (r: $R) -> bool
area_contains :: proc "contextless" (r: $R, x: $X, y: $Y) -> bool
area_intersect :: proc "contextless" (a, b: $R) -> (r: R, ok: bool)
area_inset    :: proc "contextless" (r: $R, d: f64) -> (out: R, ok: bool) // negative d grows
area_outside  :: proc "contextless" (r, hole: $R) -> (out: [4]R, n: int)
area_outside_all :: proc "contextless" (r: $R, holes: []R, out: []R) -> (n: int, ok: bool)
area_clip_segment :: proc "contextless" (a, b: [2]f64, r: $R) -> (t0, t1: f64, ok: bool)
```

| Case | Rule |
| --- | --- |
| Edges | Half-open. `area_clip_segment` alone uses the closed box, as both consumers do, so a segment along the right edge survives. |
| Empty | Zero or negative extent, or any NaN edge. Failed results are the zero value with `ok = false`. |
| NaN | Check emptiness of **both inputs before** `min` and `max`: those can return the other operand and hide a NaN. A NaN point is never inside. |
| Infinity | An infinite edge is allowed. An extent that overflows counts as infinite. A segment with a non-finite delta fails. |
| Precision | Calculations use f64. The far edge is summed first in the rectangle's own type, as the consumers do, so f32 edges agree with what they draw. |
| Rounding | Results are exact where the type can represent the computed edges; otherwise an edge is rounded. Shapes with an extent can also move the far edge by one rounding step. They are exact on a dyadic grid such as half points while magnitudes stay within the type's precision. |
| `area_inset` | A success is never empty: a result that collapses in `r`'s own type (f32 at 2^24, say) fails with the zero value. |
| Integers | Rejected at compile time by `#assert`. |
| `area_outside` | Order: above, below, left, right. Empty pieces are left out. No overlap returns `r` itself. An empty `r` returns 0. |
| `area_outside_all` | Applies the holes in order. If `out` is too small it returns `n = 0, ok = false`, and `out` may be partly written. Each hole splits a piece into at most 4, so two holes need at most 16 entries (`ui/Areas.lean` proves this bound); ordered splitting can produce 9, so 7 is not enough. Recursion depth is `len(holes)`. |
| Segment | `t0 <= t1`, both in 0..1. A point segment inside gives `0, 1`. |

A frame of width `w` is `area_outside(r, area_inset(r, w))`. If the inset fails, the frame fills `r`.

`ui.rect_contains` stays: it also rejects infinite rectangles. Document the difference at `area_contains`.

### `shapes/panel.odin`

```odin
Drop_Shadow :: struct {offset: [2]f64, blur: f64, color: [4]f32}
Panel :: struct {
	rect: gpu.Rect, radius, border: f64,
	fill, border_color: [4]f32,
	shadow: Drop_Shadow, // a zero color draws none
}
panel_records :: proc(p: Panel, clip: gpu.Rect, scale: f64, pixels: [2]int, out: ^[3]Inst) -> (n: int, ok: bool)
```

It is pure. It writes 0 to 3 records in paint order: shadow, fill, border. The caller appends them to its own list and
uses `upload` and `emit` as today. `Shape` gains `Shadow = 5`. `Inst` stays 96 bytes.

Rules, with `snap(v) = floor(v * scale + 0.5)`:

- Lengths are logical points; colors are straight RGBA in 0..1.
- Outer edges are `snap(edge)`. The border width is `max(1, snap(border))` pixels if `border > 0`, at most half the short side.
- The radius is `radius * scale`, at most half the short side.
- The clip uses `metal.edge_to_pixel`, so it matches quads and text.
- The border is drawn over the fill, as `shapes` does today. A translucent border therefore shows the fill below it.
- The shadow rectangle is the panel moved by `snap(offset)`. `blur` is the half width of the falloff, at least half a pixel.
  With `d` the distance to the shadow rectangle and `e` the distance to the panel, in pixels:
  `coverage = (1 - smoothstep(-blur, blur, d)) * (1 - clamp(0.5 - e, 0, 1))`.
- The second factor cuts out the panel, so a translucent panel does not darken.
- `ok = false, n = 0`: nil `out`, scale outside 0.25..16, `pixels` outside 1..16384, a negative extent, radius, border or
  blur, any non-finite value, any edge beyond 2^20 pixels, or an invalid color.
- `ok = true, n = 0`: nothing visible.

Shader case, after `case 4` in `shapes/shapes.metal`. Record: `b` = shadow rectangle, `a` = radius, blur, offset x, offset y.

```metal
case 5: {
    float d = rrect_distance(p, in.b, in.a.x);
    float panel = rrect_distance(p + in.a.zw, in.b, in.a.x);
    cov = (1.0 - smoothstep(-in.a.y, in.a.y, d)) * (1.0 - clamp(0.5 - panel, 0.0, 1.0));
    break;
}
```

The raster box is the shadow rectangle grown by `ceil(blur) + 1` pixels, cut by the clip.

### `window/visibility.odin`

```odin
Visibility :: enum u8 {
	Visible, // some part can be seen; assumed until a sample says otherwise
	Covered, // on screen, but nothing can be seen: other windows, another space, a locked screen
	Hidden,  // ordered out, minimised, or the application is hidden
}
// Last field of Hooks:
visibility: proc(w: ^Window, user: rawptr, visibility: Visibility),
// Last field of Backend, required when the hook is set:
visibility: proc(b: ^Backend, w: ^Window) -> Visibility,
```

`Window` gains `vis: Visibility_State` (`told: Visibility, covered: bool`) after `close`. `window_begin` resets it with the
rest. The whole decision is one procedure:

```odin
window_visibility_poll :: proc(w: ^Window, tick: bool) {
	if w == nil || w.hooks.visibility == nil || w.config.unattended || w.depth != 0 || w.startup_frame_guard || !deliverable(w) {
		return
	}
	now := w.b.visibility(w.b, w)
	if now != .Covered {
		w.vis.covered = false
	} else if now != w.vis.told {
		if !tick {return}
		if !w.vis.covered {
			w.vis.covered = true
			return
		}
	}
	if now == w.vis.told || !dispatch_begin(w) {return}
	defer dispatch_end(w)
	w.vis.told = now
	context = w.ctx
	w.hooks.visibility(w, w.user, now)
}
```

- **Covered needs two health ticks in a row** (0.1 to 0.2 s). AppKit reports a window as covered in the turn that orders it
  in. Without the delay every reopened window would flash Covered. Hidden and Visible are told at once.
- **Notifications make it fast, the tick makes it certain.** Call it with `tick = false` at the end of `imp_occlusion` and
  `imp_geometry` (`window/classes.odin:385`, `:402`), and with `tick = true` at the end of `ak_health_tick`
  (`window/backend.odin:732`), always after the existing work. The backdrop logic must not change.
- **AppKit mapping**, in `window/visibility_darwin.odin`: not `isVisible` or `isMiniaturized` is Hidden; otherwise occlusion
  bit 2 set is Visible, else Covered. A nil native window is Visible.
- **Unattended windows** are never shown, so the hook is ignored there, and the unattended backend needs no entry.
- A set hook with a backend that lacks the entry fails with `Bad_Config`, as `close_request` does.
- A hook may call `request_close` or `request_display`. It must not keep the window pointer after `close`.

Use with a popup: on `.Hidden`, call `popup.interrupt(&owner, .Hide)`. Do nothing for `.Covered`.

### `window/keys.odin`

Untyped constants, so they compare with `Key.key_code` and with any integer type. The names follow Apple's `kVK_` names.
`KEY_A` is the *position* of A on an ANSI keyboard, not the letter typed. The file comment must say so.

```text
A 00  S 01  D 02  F 03  H 04  G 05  Z 06  X 07  C 08  V 09  ISO_SECTION 0A  B 0B  Q 0C  W 0D  E 0E  R 0F
Y 10  T 11  1 12  2 13  3 14  4 15  6 16  5 17  EQUAL 18  9 19  7 1A  MINUS 1B  8 1C  0 1D  RIGHT_BRACKET 1E  O 1F
U 20  LEFT_BRACKET 21  I 22  P 23  RETURN 24  L 25  J 26  QUOTE 27  K 28  SEMICOLON 29  BACKSLASH 2A  COMMA 2B
SLASH 2C  N 2D  M 2E  PERIOD 2F  TAB 30  SPACE 31  GRAVE 32  DELETE 33  ESCAPE 35  RIGHT_COMMAND 36  COMMAND 37
SHIFT 38  CAPS_LOCK 39  OPTION 3A  CONTROL 3B  RIGHT_SHIFT 3C  RIGHT_OPTION 3D  RIGHT_CONTROL 3E  FUNCTION 3F
F17 40  KEYPAD_DECIMAL 41  KEYPAD_MULTIPLY 43  KEYPAD_PLUS 45  KEYPAD_CLEAR 47  VOLUME_UP 48  VOLUME_DOWN 49
MUTE 4A  KEYPAD_DIVIDE 4B  KEYPAD_ENTER 4C  KEYPAD_MINUS 4E  F18 4F  F19 50  KEYPAD_EQUALS 51
KEYPAD_0 .. KEYPAD_7  52 .. 59   F20 5A  KEYPAD_8 5B  KEYPAD_9 5C  JIS_YEN 5D  JIS_UNDERSCORE 5E  JIS_KEYPAD_COMMA 5F
F5 60  F6 61  F7 62  F3 63  F8 64  F9 65  JIS_EISU 66  F11 67  JIS_KANA 68  F13 69  F16 6A  F14 6B  F10 6D
CONTEXTUAL_MENU 6E  F12 6F  F15 71  HELP 72  HOME 73  PAGE_UP 74  FORWARD_DELETE 75  F4 76  END 77  F2 78
PAGE_DOWN 79  F1 7A  LEFT 7B  RIGHT 7C  DOWN 7D  UP 7E
```

Each name gets the prefix `KEY_`: 120 constants. `KEY_DELETE` is Backspace.

### `accessibility`

```odin
MAX_ELEMENTS :: 64
Role :: enum u8 {
	Checkbox,  // AXCheckBox; its value is checked
	Menu_Item, // AXMenuItem: a row of a menu
	Button,    // AXButton: a row or control of any other popup
}
Element :: struct {id: u64, name: string, x, y, width, height: f64, checked, enabled: bool, role: Role, selected: bool}
Checkbox :: Element
```

`publish` keeps its name and takes `[]Element`. Existing literals mean what they meant, because the zero role is a check box.

- `isAccessibilitySelected` answers `selected`; `accessibilityValue` is nil unless the role is `Checkbox`.
- Rejected: `checked` on another role, `selected` on a check box, an unknown role, more than 64 elements.
- A disabled element reports `isAccessibilityEnabled` false and refuses a press. It may be selected.
- For an element that is newly selected, after the existing layout notification: `Menu_Item` posts `AXMenuItemSelected` on the
  item; `Button` posts `AXSelectedChildrenChanged` on the parent.
- The press queue stays at 16. `tests/accessibility/Press.qnt` pins it, and it counts pending presses, not elements.

### `gputest/image.odin`

```odin
Image :: struct {size: [2]int, bytes: []u8} // owned, packed, top-down RGBA8
Render_Target :: struct {renderer: ^gpu.Renderer, command: ^gpu.Command, pass: ^gpu.Pass, size: [2]int}
Difference :: struct {
	matched: bool, count, worst: int, at: [2]int, got, want: [4]u8,
	bounds: [4]int, // left, top, right, bottom around the pixels over the tolerance
	sizes: [2][2]int,
}
image_destroy :: proc(i: ^Image, allocator := context.allocator)
finish_image  :: proc(k: ^Command, size: [2]int, allocator := context.allocator) -> (img: Image, st: Status)
render_image  :: proc(f: ^Fixture, size: [2]int, clear: gpu.Clear_Color, draw: proc(t: Render_Target, user: rawptr) -> bool, user: rawptr, allocator := context.allocator) -> (img: Image, drawn: bool, st: Status)
pixel      :: proc(i: Image, x, y: int) -> [4]u8               // outside: zero
sample     :: proc(i: Image, x, y, scale: f64) -> [4]u8        // pixel under a logical point
count_near :: proc(i: Image, box: [4]int, color: [4]u8, tolerance: int) -> (n: int)
compare    :: proc(got, want: Image, tolerance: int) -> (d: Difference)
describe   :: proc(d: Difference, buf: []u8) -> string
```

- Bytes are **RGBA**. `take_bgra` keeps returning BGRA.
- `render_image` makes a private target, clears it in its own pass, then lends a pass that loads. `draw` opens and ends its
  own encoders, so several passes work.
- `compare` never matches on different sizes, empty images, wrong byte counts or a negative tolerance. Tolerance is the
  largest allowed difference of any channel, alpha included. `worst` is reported even if it is tolerated.
- `describe` returns text, so `gputest` needs no `core:testing`. Use: `testing.expectf(t, d.matched, "%s", describe(d, buf[:]))`.

## Ownership and failure paths

| Path | Result |
| --- | --- |
| `ui`, `panel_records`, `keys` | No allocation, no state, nothing to free. |
| Painter upload fails | Unchanged: the last good upload stays. The caller appends panels before one `upload`. |
| Window stops inside the visibility hook | `dispatch_end` balances the depth. Nothing more is delivered. |
| A poll arrives inside another hook | Skipped without sampling. The next tick, at most 0.1 s later, catches up. |
| Health timer paused by a modal loop | Notifications still tell Hidden and Visible. Covered waits. |
| `publish` rejects one element | The old snapshot stays complete, as today. |
| `finish_image` fails before submission | The command is discarded. Status is the first error. |
| `finish_image` fails after submission | It waits for the GPU, closes the command and frees any bytes. |
| `draw` returns false | Nothing is submitted; `drawn = false`, `st = .Ok`, empty image. |
| Encoder left open by `draw` | Metal validation aborts the test. This is a test bug. |

## Lean and Quint

- **Lean, `ui/Areas.lean`: yes.** The splitting arithmetic has many edge cases. Over the integers it must prove
  `meet_exact` (a point is in the meet iff it is in both), `empty_iff`, `cover` (the four pieces are exactly the area without
  the hole) and `disjoint` (no two pieces share a point). Definitions as in the code; every proof is `simp only [...]; omega`.
  `split_count` and `splitMany_count` prove that ordered splitting covers every integer point outside all holes exactly
  once, `two_holes_bound` proves at most 16 pieces, and `inset_ok_implies_nonempty` states the nonempty postcondition on
  the converted edges. Lean does not cover floating point; the Odin tests run the real rounding.
- **Lean for the shadow: no.** The record bounds are simple, and the pixel test compares the shader with a second formula.
- **Quint for visibility: no.** The state is one enum and one flag. The Odin test runs every sequence of five events through
  the production session, 7,776 in all, which is more than a random replay would reach.
- **Accessibility:** `Press.qnt` must stay unchanged and pass.

## Acceptance tests

Expectations must come from the listed source, never from the code under test.

### `ui/areas_test.odin`

1. `areas_rules`: hand-written values for all four struct shapes and both precisions; every edge and corner; zero and negative
   extents; NaN in each position; infinite edges; a buffer that is too small; `area_outside({0,0,10,8}, {1,1,8,6})` is
   `{0,0,10,1}, {0,7,10,1}, {0,1,1,6}, {9,1,1,6}`.
2. `areas_partition`: every pair of holes with corners on 0..4 around the area 0.5..3.5, 390,625 pairs. Oracle: at each
   half-step point, count the pieces that hold it. The count must be 1 if the point is in the area and in no hole, else 0. The largest
   piece count on this grid is 7; `areas_two_holes_need_nine_pieces` shows that other coordinates need 9.
3. `areas_segment`: 331,776 cases of segment ends on 0..5 and boxes on 1..4. Oracle: integer arithmetic at 61 points along the
   segment. All crossing parameters are multiples of 1/60, so it is exact. Tolerance 1e-12.

### `shapes/panel_test.odin`

1. `panel_rules`: every rejection above; clipped-away and transparent panels; radius and border limits; half-pixel edges at 1x
   and 2x.
2. `panel_pixels`: a 32 x 20 point panel, radius 6, border 1, with a shadow, at 1x and 2x. Oracle: a CPU f64 image that finds the
   distance through the nearest corner centre (not the shader's formula), then blends in order. Every channel of every pixel
   within 1/255. The prototype reached 1.
3. `panel_translucent`: a panel with alpha 0.5 and a black shadow on white has the same centre pixel as without the shadow.

### `window/visibility_test.odin`, `window/keys_test.odin`

1. `visibility_sequences`: all 7,776 sequences of five samples from {Visible, Covered, Hidden} x {notification, tick}. Oracle: look back over the
   raw history for an earlier tick in the current covered run. Also poll in `init`, after stop and in `close`: nothing
   is delivered **and `visibility_samples` does not grow**.
2. `visibility_nested`: a poll from inside a hook does nothing, and the next tick delivers; `request_close` inside the hook unwinds
   cleanly.
3. `visibility_config`: hook without backend entry is `Bad_Config`; a nil hook with a nil entry works and takes no sample; unattended ignores
   the hook.
4. `visibility_reopen`: a second session on the same storage starts from Visible.
5. `key_codes_unique`: no two of the 120 constants share a value. The values themselves are checked against Apple's header by the
   gate, not by a second hand-made list.

### `accessibility`

1. Extend `validation_test.odin`: each rejection above; 64 elements accepted, 65 refused; equality sees `role` and `selected`.
2. New `roles_test.odin` on native elements, without a window: role strings, nil value for rows, selected and enabled answers,
   a revoked element answers false to both. Expected strings are literals: `AXMenuItem` and `AXButton`
   are the values AppKit's role constants print, and `AXMenuItemSelected` is `kAXMenuItemSelectedNotification`.
3. The existing panel and all its checks pass unchanged. Selection notifications are checked in the example below.

### `gputest/image_test.odin`

`image_round_trip`: a red left half on blue at 2x; `sample(7.5, 3)` is red and `sample(8, 3)` is blue. Change one byte by 9:
tolerance 9 matches, and tolerance 8 gives exactly
`1 pixels differ inside [3, 5, 4, 6]; worst 9 at [3, 5]: got [255, 0, 0, 255], want [246, 0, 0, 255]`.
`image_failures`: each bad input of `compare`; a refused draw; an injected failure of the texture, command, output and wait. Native counts
of made and released objects must be equal after each.

### Example, `tests/draw_helpers/consumer`

A window with one three-row menu, built only from public API: `popup` for ownership, `shapes` for the panel, `accessibility` for
rows, `window.KEY_ESCAPE` to dismiss, and the visibility hook. The middle row is disabled and the first is selected.
`--scenario visibility` drives it with `nonactivating = true` from a repeating 0.05 s timer:

| Turn | Action | Must hear | Menu |
| --- | --- | --- | --- |
| 10 | `orderOut:` | Hidden | closed with reason Hide |
| 20 | `orderFrontRegardless`, reopen menu | Visible | open |
| 30 | `hide:` on the application | Hidden | closed |
| 40 | `unhideWithoutActivation` | Visible | closed |
| 50 | `miniaturize:` | Hidden | closed |
| 70 | `deminiaturize:` | Visible | closed |
| 90 | close | nothing more | |

It must hear exactly those six values, and `isActive` must be false at every turn. If Covered is heard because another window
covers this one, the run must fail and print it, not retry. `--scenario rows` publishes the rows, reads role, selection and
enabled state back through the view, moves the selection and checks the posted notifications (build with `-define:AX_TEST_POSTS=true`).
Each scenario ends with `PASS <name>` and exit 0. Native scripting goes in `driver.odin`; `main.odin` has no AppKit use.

### Mutation controls

Each runs on a private copy. The unchanged copy passes first, the anchor occurs exactly once, the changed copy must build, and
only the named test must fail. All of these but `rows-selected` were tried on the prototypes and fail as stated.

| Control | File | Change | Caught by |
| --- | --- | --- | --- |
| `closed-edge` | `ui/areas.odin` | `px < e[2]` to `px <= e[2]` | `areas_rules` |
| `lost-strip` | `ui/areas.odin` | drop the right-hand piece | `areas_partition` |
| `empty-dropped` | `ui/areas.odin` | remove the emptiness check before `min`/`max` | `areas_rules` (NaN) |
| `segment-parallel` | `ui/areas.odin` | accept a parallel segment outside | `areas_segment` |
| `shadow-under` | `shapes/shapes.metal` | remove the cut-out factor | `panel_pixels` (off by 15) |
| `border-half` | `shapes/panel.odin` | border without scale | `panel_pixels` at 2x |
| `covered-at-once` | `window/visibility.odin` | skip the second tick | `visibility_sequences` |
| `repeat` | `window/visibility.odin` | drop the "already told" check | `visibility_sequences` |
| `after-stop` | `window/visibility.odin` | drop `!deliverable(w)` | `visibility_sequences`, by the sample count only: `dispatch_begin` still blocks delivery |
| `hidden-native` | `window/visibility_darwin.odin` | drop the `isVisible` test | native scenario (hears Covered) |
| `rows-selected` | `accessibility/element_darwin.odin` | `isAccessibilitySelected` always false | `roles_test` |
| `tolerance` | `gputest/image.odin` | treat every difference as tolerated | `image_round_trip` |
| `bgra` | `gputest/image.odin` | drop the channel swap | `image_round_trip` |

## The `verify:draw-helpers` task

Add to `mise.toml`, after `verify:popup`:

```toml
[tasks."verify:draw-helpers"]
description = "Verify area arithmetic, panel pixels, window visibility, key names, popup row roles and image comparison: Lean, checked and speed tests, native example and mutation controls"
depends = ["build:raven"]
env = { MTL_DEBUG_LAYER = "1" }
run = "python -B tests/draw_helpers/check.py"
```

- Append `"verify:draw-helpers"` to `depends` of `[tasks.test]`.
- Append `".raven/raven lean prove ui/Areas.lean"` to `run` of `test:ui`.
- In `verify:packages`, after the `popup/consumer` line, add:
  `production_deps tests/draw_helpers/consumer --require window --require shapes --require popup --require accessibility --forbid bridge --forbid scene_paint --forbid gputest`

`tests/draw_helpers/check.py` copies the `Harness` of `tests/close_request/check.py` (evidence in `.raven/draw-helpers-check.*`,
temporary files through `scripts/odin_paths.py`, one process group per child, no retries). Gates, stopping at the first failure:

1. **Tools**: macOS, Odin dev-2026-12, `.raven/raven`, `lean`, `xcrun`.
2. **Hygiene**: `ui/areas.odin` imports only `base:intrinsics`; `window/visibility.odin` and `window/keys.odin` import nothing;
   `gputest/image.odin` imports only `core:fmt`, `core:math`, `../gpu`; the example's `main.odin` does not mention AppKit,
   `core:sys/darwin` or `objc_send`.
3. **Key names**: read `kVK_*` from
   `$(xcrun --show-sdk-path)/System/Library/Frameworks/Carbon.framework/Versions/A/Frameworks/HIToolbox.framework/Versions/A/Headers/Events.h`.
   Drop `ANSI_`, turn `LeftArrow` and the like into `Left`, convert to upper snake case. Names and values must equal
   `window/keys.odin` in both directions, 120 of each. A missing header is a failure.
4. **Lean**: `.raven/raven lean prove ui/Areas.lean`; the file has the four theorems and no `sorry`, `axiom` or `native_decide`.
5. **Tests**: the named tests of `ui`, `shapes`, `window`, `accessibility` and `gputest`, in `none` and `speed`, with `-vet`,
   `ODIN_TEST_THREADS=1`, `ODIN_TEST_INLINE=true` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`. Read the names from the new test files; the number
   of finished tests must equal them. No leak, bad free or skip in the output.
6. **Native**: build the example in both modes; run each scenario once, one process at a time, 20 s limit.
7. **Controls**: the table above. Copy only the changed package; link the other top-level directories, as `gputest/check.py:1022` does.
8. **Unchanged sources**: SHA-256 of all inputs before and after.

The last line is `DRAW HELPERS CHECK PASS`, or `DRAW HELPERS CHECK FAIL: <reason>` with exit 1. Builds and headless tests of
gates 5 and 7 are independent: run them in a pool of 4 with separate output files. Native windows never run in parallel.

## Files

| File | Change |
| --- | --- |
| `ui/areas.odin`, `ui/areas_test.odin`, `ui/Areas.lean` | new |
| `shapes/panel.odin`, `shapes/panel_test.odin` | new |
| `shapes/shapes.odin`, `shapes/shapes.metal`, `shapes/README.md` | `Shadow = 5`, its shader case, its table row, a panel paragraph |
| `window/visibility.odin`, `window/visibility_darwin.odin`, `window/keys.odin` | new |
| `window/visibility_test.odin`, `window/keys_test.odin` | new |
| `window/types.odin` | last fields of `Hooks`, `Backend` and `Window` |
| `window/session.odin` | `visibility_backend_ok` in `window_begin` |
| `window/backend.odin` | entry in the three backends; poll in `ak_health_tick` |
| `window/classes.odin` | poll in `imp_occlusion` and `imp_geometry` |
| `window/fake.odin` | `visibility`, `visibility_samples` and the backend entry. Not a ledger operation: existing ledger tests must not change. |
| `accessibility/bridge_darwin.odin`, `view_darwin.odin`, `element_darwin.odin`, `validation_test.odin` | roles, selection, 64 elements |
| `accessibility/roles_test.odin` | new |
| `gputest/image.odin`, `gputest/image_test.odin` | new |
| `tests/draw_helpers/check.py`, `consumer/main.odin`, `consumer/driver.odin` | new |
| `mise.toml`, `README.md`, `window/design.md`, `ODIN-PACKAGES.md` | task and short documentation |

## Implementation instructions

Do not commit. Do not touch `vendor/`, `popup/`, any `backdrop*` file, or an existing expectation. Report every check that did not run.

1. Run `mise run build:raven`, then `test:window`, `test:shapes` and `verify:accessibility`, to know the starting state.
2. Write `ui/areas.odin`. Internals: `edges_of(r) -> [4]f64` chooses the field names with `when intrinsics.type_has_field`;
   `area_of(R, e)` goes back; `edges_some`, `edges_meet` and `edges_outside` work on edges. Every public procedure is a thin
   wrapper. Use separate `$X, $Y` for the point: a single `$T` turns two untyped integers into `int`.
3. Write the three `ui` tests and `ui/Areas.lean`. Run the proof. Do not weaken a theorem to make it pass.
4. Add `Shadow = 5`, the shader case and `shapes/panel.odin`. Validate every input before any conversion to f32 or int.
5. Write the panel tests, with the CPU image as the oracle. If the shader and the oracle differ by more than 1, find out why; do not raise the
   tolerance.
6. Write `gputest/image.odin` and its tests. Use the in-package `inject` seam for failures. Use the new helpers in `panel_test.odin`.
7. Add the fields to `Hooks`, `Backend` and `Window`, each last in its group, then `window/visibility.odin` exactly as above, plus
   `visibility_backend_ok(b, config, hooks)`: true if the hook is nil, the config is unattended, or the entry exists.
8. Add `ak_visibility` and put it in `appkit_backend`, `resident_backend` and `retained_backend`. Leave `unattended_backend`. Add the three poll
   calls after the existing statements. `ak_health_tick` returns early while draining or unbound; keep the poll after those returns.
9. Extend the fake, write the four visibility tests, and run all of `test:window`. All tests that passed in step 1 must still pass.
10. Write `window/keys.odin` from the table, and the uniqueness test.
11. Generalize `accessibility`: rename the struct to `Element`, add the alias, replace the four arrays of 16 (`boxes`, `candidate` and both `items`)
    with `MAX_ELEMENTS`. Leave `press.odin` alone. In `native_publish`, post selection changes after `layout_changed`. Compare with the old snapshot
    by id: an id that was not selected, or did not exist, is newly selected.
12. Add `isAccessibilitySelected` with the encoding `B@:`. Read the role from the element state on each call. Write the tests, then run
    `verify:accessibility`.
13. Write the example and its driver. Follow `tests/close_request/consumer`. Invalidate the timer before `request_close`.
14. Write `check.py`, then the `mise.toml` changes.
15. Document: "Panels" in `shapes/README.md`; "Visibility" after "Close requests" in `README.md`, with the popup line; a sentence each in
    `window/design.md` and `ODIN-PACKAGES.md`.
16. Run, in this order: `test:ui`, `test:shapes`, `test:gputest`, `test:window`, `verify:accessibility`, `verify:close-request`,
    `verify:popup`, `verify:packages`, `verify:draw-helpers`. Keep the exit status and log path of each.
17. Update the status line of this file.

## Gekko gaps and duplicated code

Closed by this slice: the last three gaps of `gekko-popup.md` section 11 (key names, row roles, panels) and its missing hide hook.

Gaps that stay in Gekko:

- No menu *container* element, no check mark and no submenu state in `accessibility`.
- No Gaussian shadow, inner shadow, or different radius per corner.
- No geometry for integer rectangles. Emaki and Bukko use them for pixel boxes, with their own overflow rules.
- `Hooks` cannot tell minimised from ordered out. No caller needs it except Bukko's reader; see the table.

Written more than once in Emaki and Bukko:

- the rectangle and segment procedures in the table below;
- rounded-rectangle records: Emaki `bento_view/build.odin` and `widgets/paint`;
- offscreen render, readback and BGRA to RGBA conversion in about 17 test files;
- key constants in about 15 files;
- native window observers in Bukko `reader_window/host.odin` that bind AppKit outside Gekko.

## Migration table

Order: Gekko, then the Emaki pin, then the Bukko pin, because Bukko takes Gekko through Emaki. Paths are below `odin/`. Task names are from
each repository's `mise.toml`; where no focused task was found, the package's `odin test` is named.

| Consumer file | Deletes | Keeps | Must still pass |
| --- | --- | --- | --- |
| Bukko `highlight_popover/geometry.odin:136` | `inside` | placement, and the closed test in `pick` | `verify:highlight-popover` |
| Bukko `reader_window/connections.odin:131`, `direction_menu.odin` | `conn_in`, flat panel and frame quads, key constants | rows, text, `conn_quad` | `verify:reader-connections`, `verify:reader-direction`, `test:reader-window` |
| Bukko `reader_window/popover_view.odin` | the 2-point frame arithmetic | strip preparation, `pop_quad` | `verify:highlight-popover` |
| Bukko `reader_window/host.odin:432-700` | the three notification observers and `host_native_sample` | `core_native_state`, fed from the hook: Hidden and Covered both pause. Its separate "miniaturized" input needs a review first. | `test:reader-window`, `verify:reader-eviction` |
| Bukko `reader_window` key files, `canvas_window/input.odin`, `pane.odin` | `KEY_*` and local code constants | bindings | `verify:reader-find`, `test:canvas-window` |
| Bukko `library_window/modal.odin:128,160` | `inside`, `modal_outside` | modal session. Note: for an empty clip it returned 1 piece, the new code returns 0. | `modal_test`, `test:library-window` |
| Bukko `library_window/host.odin:464` | `host_clips` body | its two callers and `[16]` buffers | `verify:library-window` |
| Bukko `library_window/controller/side_pane.odin:80` | `inside_f` | docking | `verify:left-pane` |
| Bukko `left_pane:226`, `highlight_panel/view.odin:182`, `canvas_minimap:90`, `popups:185` | the local hit test | everything else | `verify:left-pane`, `verify:highlight-panel`, `verify:canvas-minimap`, `odin test` of `popups` |
| Bukko `canvas_window/pane_layout.odin:50`, `canvas/hit.odin:46` | the comparison inside | search order | `test:canvas-window`, `test:canvas` |
| Bukko `canvas_view/builder.odin:453` | `clip_segment` | its caller at `:428` | `test:canvas-view` |
| Bukko `canvas_view/paint.odin:236`, `panel.odin:25` | `card_surface`, `card_border`, `panel_outline` arithmetic | card layout and colors. The offset shadow gets a cut-out: review translucent cards. | `test:canvas-view` pixels |
| Bukko `preferences_panel/view.odin:133`, `appearance/view.odin:244`, `reader_window/strip_frame.odin:70` | intersection. An empty result used to keep its origin; check that no caller reads it. | viewport integers | `verify:preferences-panel`, `verify:appearance`, `test:reader-window` |
| Emaki `hop/controller.odin:227`, `metalview/frame.odin:31` | `rect_intersect` | everything else | `verify:hop`, `test:metalview` |
| Emaki `editor_scene/scene.odin:266` | the arithmetic | its extra validation | `odin test` of `editor_scene` |
| Emaki `bento_view/interaction/geom.odin:15,20`, `build.odin:199` | hit test, intersection, `b_rrect` and `b_border` pairs that form a panel | grid, colors | `verify:bento-view` |
| Emaki `drawing_window/layout.odin:104`, `rich_editor/canvas.odin:79`, `strip_window/canvas.odin:93,104`, `pdf_reader/geometry.odin:207`, `diagram/spatial.odin:65` | the half-open test, and the strip intersection | the closed test at `spatial.odin:69` | `test:drawing-window`, `test:rich-editor`, `verify:strip-window`, `test:pdf-reader`, `test:diagram` |
| Emaki `chart_view/build.odin:173`, `code_editor/hop.odin:196`, `diagram_view/frame.odin:140`, `pdf_reader/frame.odin:344`, `rich_editor/layout.odin:28`, `workspace_host/decision/decision.odin:158` | intersection | result conventions | `test:chart-painter`, `verify:code-editor`, `test:diagram-view`, `test:pdf-reader`, `test:rich-editor`, `test:workspace-host` |
| Emaki `document_host/native/overlay.odin:155`, `providers.odin:104` | `clip_segment`, outline strips | selection rules | `verify:document-view` |
| Emaki `strip_window/compose.odin:452` | border strips | focus colors | `verify:strip-window` pixels |
| Emaki `composer/native/adapter.odin`, `diagram_window`, `drawing_window/plan`, `mac/hop_route`, `mac/vim_route`, `terminal/app`, `workspace_host/code_hop.odin` | key constants | routing | `test:composer`, `test:diagram-window`, `test:drawing-window`, `test:mac`, `verify:terminal-native`, `test:workspace-host` |
| Emaki `composer/journey`, `diagram_window/journey.odin:90` | occlusion polling | the journey | `verify:composer`, `smoke:diagram-window` |
| GPU tests in both, for example `drawing_view/harness_test.odin:270`, `strip_window/gpu_test.odin:120`, `reader_window/gpu_test.odin:103` | render, read, convert and compare code | scenes and expected values. Tests that check BGRA bytes keep `take_bgra`. | the same tests, with the same expected pixels |
| **Do not migrate:** Emaki `charts/charts.odin:62`, `pdf_embed/coords.odin:52`; `document_host/geometry.odin`, `library/geometry.odin`, `document_pdf/geometry.odin` (integers); `pdf_source/geometry.odin:54` (nested shape) | nothing | all: closed on purpose, or another type | all |

## Left open

- **Adoption** in Emaki and Bukko, in the table above.
- **VoiceOver itself.** The tests read the accessibility objects. Nobody has listened to a menu yet.
- **Covered, natively.** The test scripts it. The prototype heard it natively only through the `hidden-native` control. A real covering
  window, a second space and a locked screen were not tried.
- **How the shadow looks.** The falloff is a smoothstep, not a Gaussian. It is cheap and bounded, but a designer has not compared them.
- **1x on a real display.** Pixels are checked offscreen at both scales.

## Implementation notes

- `mise run verify:draw-helpers` runs the key-name comparison, the Lean proof, the new tests in `none` and `speed`, the
  two native scenarios and the 13 mutation controls, `rows-selected` included.
- `area_inset` refuses an already empty input, also when `d` is negative, and a result that collapses in the returned type.
- `pixel` and `sample` return zero for malformed bytes and non-finite coordinates.
- `AXSelectedChildrenChanged` is posted only with a parent; `AXValueChanged` only for check boxes.
- A panel less than two pixels thick has a border thinner than one pixel (the clamp to half the short side).
- Three older `accessibility` test files gained `#+test`: the example brings the package into `verify:packages`, which
  rejects untagged test files.

## Design evidence

Run on this machine with Odin dev-2026-12, on scratch copies. No repository task was run, and the baseline gate results are not known.

| Check | Result |
| --- | --- |
| Area tests, `none` and `speed` | pass; at most 7 pieces for two holes on the old half-point grid only (ordered splits can need 9) |
| `ui` package with the new file, both modes | 47 tests pass |
| `Areas.lean`, warnings as errors | accepted by `lean`; not yet run through the Raven CLI |
| Panel pixels at 1x and 2x with Metal validation, `none` | worst difference 1/255 |
| Visibility sequences on the fake; whole `window` package with the change | pass; 310 tests pass |
| Native scenario | Hidden, Visible, Hidden, Visible, Hidden, Visible; application never active; no Covered |
| AppKit, raw | after `orderFrontRegardless` the occlusion bit is still clear in the same turn; ordering out, hiding and showing the application each post an occlusion notification |
| Accessibility change with the unmodified tests and native panel | 13 tests and the panel pass. The new role answers and notifications were compiled, not tested. |
| Image helper, both modes | pass, with the exact text above |
| Key table against the SDK header | 120 of 120 agree |
| Mutation controls, except `rows-selected` | each failed as listed. `after-stop` first survived, which is why the sample count is asserted. |
