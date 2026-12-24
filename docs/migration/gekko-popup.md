# Anchored popups, menus and popovers

Status: Gekko side of slice `gekko-popup` implemented in `popup/`, base `5a7fe713`. Gate: `mise run verify:popup`.
No consumer has adopted it (section 10), and the gaps in sections 11 and 13 stay open.
Consumers read: Emaki `56306a37`, Bukko `b299628`, and the uncommitted `bukko-library-menu` checkout on base `976d9944`.
Consumer paths below are relative to `emaki/odin` or `bukko/odin`. "Must" marks a requirement.

One new package, `popup`, decides three things: where a popup goes, which popup owns an event, and which menu row is
selected. It draws nothing, holds no strings and knows no documents. Consumers are not changed in this slice.

## 1. Current gap

Gekko has no popup code. `ui/input.odin:56` gives capture and focus for one scene, but has no layers, no outside press,
no keys and no focus restore. Each consumer therefore wrote its own.

| Site | Placement | Press outside | Escape | Blur | Release or repeat after closing |
| --- | --- | --- | --- | --- | --- |
| Bukko highlight popover, `reader_window/popover_input.odin:16`, `:146`, `:208`, `:230` | `highlight_popover/geometry.odin:61` | closes and passes; kept if text is unsaved | steps back, then closes | stays open | held Escape swallowed |
| Bukko direction menu, `reader_window/direction_menu.odin:49`, `:108` | fixed corner, `:25` | closes and passes | closes | closes | held Escape swallowed |
| Bukko library menu, `library_menu/menu.odin`, `library_window/modal.odin` (both in its slice) | `place` in the same file | closes and consumes | closes, also on a repeat | closes | release swallowed; held keys are not |
| Bukko settings dialog, `library_window/modal.odin:134` | centered by its panel | given to the panel, which discards the edits | given to the panel | stays open | release swallowed |
| Bukko connections, `reader_window/connections.odin:226`, `:269`, `:327` | fixed, `:96` | closes and consumes | closes | stays open | release swallowed |
| Bukko canvas tag selector, `canvas_window/pane.odin:251`, `:465` | fixed | closes and consumes | closes the selector, then the pane | not handled in the pane | release swallowed |
| Bukko library overlay pane, `library_window/controller/side_pane.odin:220` | docked or overlaid | closes and consumes | product rule | not a popup rule | not handled |
| Bukko tag picker, `library_window/controller/tags.odin:276` | inline strip | none | none | none | Enter repeat ignored |
| Emaki Hop, `mac/hop_route/route.odin:216`, `:237` | inline, centered on a row, `hop/overlay.odin:262` | cancels | cancels | cancels | held key swallowed |
| Emaki Bento tooltip, `bento_view/interaction/route.odin:1245` | below, else above | none | none | hides | none |
| Emaki chart tooltip, `charts/tooltip.odin:117` | right, else left | none | none | hides | none |

Corrections to the brief:

- **Emaki has no completion popup, theme picker, language picker or editor menu in Odin.** `rich_editor/completion_test.odin`
  tests GPU command completion. The only menus are native `NSMenu` items (`file_window/host_darwin.odin:332`). The current
  Emaki consumers are two tooltips and `list_nav`.
- **Hop is not an anchored popup.** Its labels sit on text rows and it never takes focus. It shares only the held-key rule.
- **`bukko/odin/popups` is a different thing.** It is a stack of movable, resizable document windows with a cascade. It stays.
- **No consumer has type-ahead**, so there is none here. No Odin consumer has disabled rows either; they are included because
  the brief asks for them and they need only one argument.

## 2. What the existing code guarantees

| Site | Limits | Colour | Coordinates | Errors | Ownership | Tests |
| --- | --- | --- | --- | --- | --- | --- |
| Highlight popover | 340x216, edge 10, gap 6, note 8192 bytes | consumer quads, five tints | f64 points, y down | `ok = false` if no space | host owns row clone, draft and IME session | 8 pure, 11 host, 2 pixel, 2 native, 7 app; Lean `Placement.lean`; `popover.qnt` |
| Direction menu | 220x100, three rows | fixed quads | f64 points | none | one flag in `Core` | 4 menu tests, pixels, `direction.qnt` |
| Library menu | 264 wide, 8 rows of 28, edge 8, gap 4, window at least 200 | settings palette | whole points | `open` returns false | value state, subject checked before running | 6 pure, 8 app; `Place.lean`; `menu.qnt` |
| Connections | 560 wide, 10 rows of 22, edge 4 | fixed quads | f64 points | hidden below 80 points | link borrowed by host | `connections.qnt`, 1 host test |
| Canvas selector | pane width | `cv.Panel_Kind` | f64 boxes | none | `Ui` value | 7 pane tests |
| Bento tooltip | width capped at the window, height 26, gap 4 | theme tokens | f32 points | inactive result | view value | 4 tooltip tests |
| Chart tooltip | three overflow tiers | theme tokens | f32 points | bad numbers become 0 | borrows metrics | Rust oracle, `Charts.lean` |

All of them use top-left points with y down, and all use half-open rectangles for hits. `popup` does the same.
Colour never enters the package.

### Where they disagree

| Question | Behaviours | Decision |
| --- | --- | --- |
| Which side when neither fits | popover and tooltips use the opposite side; library menu and the Rust More popup use the preferred one | option `Flip`: `Always` or `To_Fit` |
| When a side fits | one bound (tooltips, Rust), both bounds (popover, library menu) | both bounds. The final result is the same after clamping (section 8). |
| Alignment | start, center, end | option `Align` |
| Whole pixels | library menu rounds to points, the others do not | option `scale`; 0 keeps exact points |
| Bad numbers | charts turn them into 0; others do not check | refused, `ok = false` |
| Press outside | consumed, passed, or kept for unsaved text | option `Outside` |
| Row runs on | press (library menu), matching release (all others) | option `Activate` |
| Hover under a popup | swallowed (library, connections) or passed (reader popups) | passed only if every open layer passes outside presses |
| Pointer Enter and Leave | swallowed by the library, passed by connections | always passed, so content can clear its hover |
| Wheel outside | trapped, closes and passes, or passes | option `Wheel` |
| Command chords | swallowed, close and pass, or pass | option `Chord` |
| Unknown plain keys | swallowed, except by connections | option `Other` |
| Blur | closes or stays | option `stay` |
| Swallowed release after a blur | library and reader forget it | kept until the release or the next press. This is stricter and leaks nothing. |
| Escape repeat | library menu closes on it; others ignore it | only a fresh Escape closes |
| Held key after closing | only Escape in the reader; any key in Hop | any key the popup consumed, including its release |
| End of a list | wraps (library menu) or stops (`list_nav`, tag picker, connections, canvas) | option `wrap` |
| First use before drawing | refused only by the library menu | option `needs_paint` |

## 3. User journey

1. A press on a trigger opens a menu next to it. The release of that press does nothing else.
2. The menu lies fully inside the safe area, below the trigger, or above it when only that side fits.
3. Arrow keys, Home and End move over enabled rows. Return or a click runs one row, once, and the menu closes.
4. Escape closes only the topmost popup. Focus returns to what had it before.
5. A press outside closes the menu. The consumer chose whether the content also receives that press. If it does, it
   receives the whole gesture; if not, it receives none of it.
6. Holding a key that closed a popup does not repeat into the content.
7. Switching away, hiding, resizing or closing the window follows the popup's policy. Closing the window restores nothing.

## 4. Invariants

- **I1 Inside.** A placed rectangle is inside the safe area reduced by `inset`, and has positive size.
- **I2 Clear.** Unless `fit == .Clamped`, the full `gap` separates it from the anchor. `.Clamped` occurs only when no allowed
  side fits.
- **I3 One gesture, one owner.** The release and drags of a press go where its press went, even if the popup closed meanwhile.
- **I4 One key, one owner.** The same holds for the release of a key. A repeat never reaches a popup or content that did not
  get the press.
- **I5 One stack.** Only the top layer gets keys. A layer never outlives the one below it.
- **I6 Focus returns once.** Closing layers yields the focus saved by the lowest one closed. `end` and `replace` yield none.
- **I7 Runs once.** With `dismiss`, a layer is closed before its choice is returned, so its token cannot choose again.
- **I8 Refusals change nothing.** A failed `open` or `replace` leaves the owner bit for bit unchanged.
- **I9 Portable.** The package imports only `core:math`. It allocates nothing and calls no callback.

## 5. Public API

Package `gekko_popup` in `popup/`. All procedures are `"contextless"`. Everything not listed here is `@(private)`.

### 5.1 Placement, `popup/place.odin`

```odin
Rect  :: struct {x, y, w, h: f64} // top-left origin, y down
Side  :: enum u8 {Below, Above, Right, Left}
Align :: enum u8 {Start, Center, End} // along the anchor edge
Flip  :: enum u8 {
	To_Fit, // use the opposite side only if it fits, else clamp on the preferred side
	Always, // use the opposite side whenever the preferred one does not fit, then clamp
	Never,
}
Fit   :: enum u8 {Preferred, Flipped, Clamped}

Placement :: struct {
	side:     Side,
	align:    Align,
	flip:     Flip,
	gap:      f64,    // points between anchor and popup
	inset:    f64,    // points kept free on every side of the safe area
	min_room: [2]f64, // refuse when the inset safe area is smaller
	scale:    f64,    // 0: exact points. Otherwise device pixels per point, 0.25 ..= 16
}
Placed :: struct {rect: Rect, side: Side, fit: Fit}

place    :: proc "contextless" (anchor: Rect, want: [2]f64, safe: Rect, p: Placement) -> (out: Placed, ok: bool)
contains :: proc "contextless" (r: Rect, x, y: f64) -> bool // half-open; false for NaN
```

`want` is the largest size; the result is smaller when the safe area is. A zero-size anchor is valid and places a popup at a
point. For unequal margins, pass a smaller `safe`.

Algorithm. `k` is `scale`, or 1 when `scale` is 0. `dn(v)` and `up(v)` are `v` when `scale` is 0, otherwise
`floor(v*scale + 1e-6)` and `ceil(v*scale - 1e-6)`. The tolerance absorbs products such as `20.000000000000004`.

```text
lo = up(safe.lo + inset)      hi = dn(safe.hi - inset)      room = hi - lo
size = min(up(want), room)    a0 = dn(anchor.lo)            a1 = up(anchor.hi)      g = up(gap)

main axis:   before = a0 - g - size     after = a1 + g      fits(p) = lo <= p and p + size <= hi
             preferred fits                     -> preferred, Preferred
             flip != Never and opposite fits    -> opposite,  Flipped
             flip == Always                     -> into(opposite),  Clamped, side = opposite
             otherwise                          -> into(preferred), Clamped, side = preferred
cross axis:  Start a0;  Center (a0 + a1 - size)/2, floored when scale != 0;  End a1 - size;  then into(..)
into(p) = max(lo, min(p, hi - size))            result = everything / k
```

`ok` is false, with a zero result, if any input is nonfinite or beyond 2^30 after scaling; an anchor or safe extent is
negative; `want` is not positive; `gap`, `inset` or `min_room` is negative; `scale` is out of range; `room` is not positive; or
`room` is below `min_room*k`. NaN must fail each test, so write the tests in the accepting form.

With `scale` set, all intermediate values are whole numbers below 2^53, so f64 arithmetic is exact and the integer proof
applies. The division by `k` is exact at 1x, 2x and 4x.

### 5.2 Ownership, `popup/owner.odin`

```odin
MAX_DEPTH :: 4

ID    :: distinct u64 // chosen by the consumer, nonzero
Focus :: distinct u64 // opaque to Gekko
Part  :: distinct u32 // a row or control inside a popup; 0 is none
Token :: struct {id: ID, serial: u64} // one opening; zero is none

Outside   :: enum u8 {Consume, Pass, Keep} // Keep: stay open and consume
Escape    :: enum u8 {Close, Report}
Chord     :: enum u8 {Consume, Close_Pass, Pass} // Command, Control or Option chords the popup does not own
Other     :: enum u8 {Consume, Pass}             // plain keys mapped to .Other
Wheel     :: enum u8 {Trap, Close_Pass, Pass}    // wheel outside every layer
Activate  :: enum u8 {Release, Press}
Interrupt :: enum u8 {Blur, Hide, Resize}

// The zero value is the strictest: everything is consumed, and every interrupt closes.
Policy :: struct {
	outside: Outside, escape: Escape, chord: Chord, other: Other, wheel: Wheel, activate: Activate,
	stay:        bit_set[Interrupt; u8], // these do not close it
	needs_paint: bool, // choose nothing before mark_painted
	dismiss:     bool, // a choice closes this layer and each parent that also has dismiss
	text:        bool, // holds a text field: Return repeats are delivered
}

Reason :: enum u8 {None, Requested, Outside, Escape, Chord, Wheel, Chosen, Replaced, Blur, Hide, Resize, Ended}
Closed :: struct {
	tokens:  [MAX_DEPTH]Token, // top first
	count:   int,
	reason:  Reason,
	focus:   Focus, // meaningful only when restore
	restore: bool,
}

Opening :: struct {
	id: ID, rect: Rect, policy: Policy,
	focus:       Focus, // what has focus now
	parent:      Token, // zero for the first popup, otherwise the current top
	claim_press: bool,  // the press now being handled opened it
	claim_key:   bool,  // the key press now being handled opened it
	key_code:    u16,
}
Open_Error :: enum u8 {None, Invalid_Argument, Occupied, Stale, Depth, Press_Held, Exhausted, Ended}

Pointer_Kind  :: enum u8 {Enter, Leave, Move, Down, Drag, Up} // same meaning as window.Pointer_Kind
Pointer_Event :: struct {kind: Pointer_Kind, x, y: f64, part: Part}
Key           :: enum u8 {Other, Escape, Enter, Up, Down, Left, Right, Home, End, Tab, Back_Tab}
Key_Event :: struct {
	code:      u16,  // physical key
	key:       Key,
	up:        bool,
	repeat:    bool,
	chord:     bool, // Command, Control or Option is held
	owned:     bool, // the popup handles this chord or key itself
	composing: bool, // an input method has marked text
}

Reply :: struct {
	consumed: bool,   // false: route the event to the content
	inside:   bool,   // the point is in target
	blocked:  bool,   // a popup refused to close, or refused a chord
	repeat:   bool,
	target:   Token,  // live popup that handles the event
	key:      Key,    // for target
	part:     Part,
	chosen:   Token,  // this popup's part was chosen; it may already be closed
	closed:   Closed,
}

Owner :: struct { /* plain value, no pointers; fields internal by convention */ }

open         :: proc(o: ^Owner, p: Opening) -> (Token, Open_Error)
replace      :: proc(o: ^Owner, t: Token, p: Opening) -> (Token, Closed, Open_Error)
close        :: proc(o: ^Owner, t: Token) -> Closed // t and everything above; stale is a no-op
interrupt    :: proc(o: ^Owner, why: Interrupt) -> Closed
end          :: proc(o: ^Owner) -> Closed // the window is closing
top          :: proc(o: ^Owner) -> Token
live         :: proc(o: ^Owner, t: Token) -> bool
hit          :: proc(o: ^Owner, x, y: f64) -> Token // topmost layer under the point
set_policy   :: proc(o: ^Owner, t: Token, p: Policy) -> bool
set_rect     :: proc(o: ^Owner, t: Token, r: Rect) -> bool // false if stale or invalid; a changed rect needs a new mark_painted
mark_painted :: proc(o: ^Owner, t: Token) -> bool
pointer      :: proc(o: ^Owner, e: Pointer_Event) -> Reply
wheel        :: proc(o: ^Owner, x, y: f64) -> Reply
key          :: proc(o: ^Owner, e: Key_Event) -> Reply
claims_key   :: proc(o: ^Owner, e: Key_Event) -> bool // for performKeyEquivalent; changes nothing
choose       :: proc(o: ^Owner, t: Token, part: Part) -> Reply // keyboard activation of the top layer
```

Hosts apply a reply in this order: restore focus if `closed.restore`; act on `chosen`; act on `target`; then, only if
`consumed` is false, pass the event to the content. Restoring first matters: a passed press may move focus itself.

### 5.3 Rules

**Opening.** Check in this order: ended `Ended`; zero id or a rect that is nonfinite, beyond 2^30 or empty `Invalid_Argument`;
content holds a press and `claim_press` is false `Press_Held`; serial at `max(u64)` `Exhausted`. Then for `open`: no parent while
something is open `Occupied`; unknown parent `Stale`; parent not on top `Occupied`; four layers `Depth`. For `replace`: an unknown
token is `Stale`, and `Opening.parent` and `Opening.focus` are ignored, because the new layer inherits the saved focus.
Success increments the serial. `claim_press` turns the content's press into a swallowed one. `claim_key` marks `key_code` as
held, so its repeats and release are swallowed.

**Press state** is one of None, Content, Swallow or Popup(token, part). When a layer closes while it holds the press, the state
becomes Swallow. This one rule keeps the release from leaking.

| Event | Rule |
| --- | --- |
| Down, nothing open | Content; not consumed |
| Down in the top layer | consumed, `target`, Popup(token, part). Before the first paint with `needs_paint`, the part is dropped. With `Activate.Press`, a nonzero part is chosen now. |
| Down in a lower layer | close the layers above it, then as above |
| Down outside | close from the top. A `Keep` layer stops this: consumed, `blocked`, Swallow. If all closed, the press passes only if every closed layer was `Pass`; otherwise consumed, Swallow. |
| Drag, Up | Content: not consumed. Swallow: consumed. Popup: consumed, `target` is the pressed layer. None: consumed only while something is open. Up resets the state to None. |
| Up that chooses | same layer on top, point in that layer, same nonzero part as Down, painted if required |
| Move | the button is up, so reset the state to None. In a layer: consumed, `target`. Outside: consumed unless every layer is `Pass`. |
| Enter, Leave | never consumed, no change |

In the `Keep` case `target` is the top layer, which blocked. A new Down first resets a stale state, so a lost release heals. A closing in the "lower layer" case also stops at `Keep`; then
the press is consumed and no layer receives it.

**Keys.**

| Event | Rule |
| --- | --- |
| Up | consumed if the code is held, then cleared |
| Repeat | A release forgets the fresh press. If the fresh press passed and the top layer is unchanged: passes. If held: delivered only to the layer that got the press and is still on top, and swallowed otherwise. If neither: swallowed while something is open. Escape repeats are never delivered. A refused (`blocked`) chord was delivered to no layer, so its repeats are swallowed. Return repeats need `text`. |
| Fresh, nothing open | passes |
| Fresh while composing | consumed, delivered to the top layer. Nothing closes. |
| Fresh chord, not owned | walk down from the top: `Consume` stops with `blocked`; `Pass` stops and passes; `Close_Pass` closes and continues. If all closed, it passes. |
| Fresh Escape | `Close`: closes one layer. `Report`: delivered. |
| Fresh `.Other`, not owned | passes if the policy is `Pass`, otherwise delivered |
| Fresh Return before paint, with `needs_paint` | swallowed |
| Anything else | consumed, delivered |

A fresh press sets or clears the held bit according to `consumed`. macOS sends no key release while Command is down, and this
heals it. Codes from 0 to 255 are tracked. Larger codes do not occur on macOS; they are consumed while a popup is open but
their release passes afterwards.

**Wheel.** In a layer: consumed, `target` is that layer. Outside: walk down as for chords, with `Trap` consuming for the top
layer (`blocked`, `target` the top).

**Interrupts.** Close from the top while the layer does not list the cause in `stay`. The first layer that stays also keeps those
below it. `Blur` and `Hide` also drop a press held by the content, because every host cancels its own capture then. Swallowed
presses and held keys survive.

**Choosing.** `choose` needs a live top token, a nonzero part and a painted layer if required. Otherwise it returns a zero reply
and changes nothing. Consumers check `reply.repeat` themselves only for `text` popups.

**Ending.** `end` closes everything without restoring focus. Later openings return `Ended`. To reuse the storage, assign `{}`.

### 5.4 Rows, `popup/list.odin`

Optional helper for equal-height rows. It is separate state, so a popup without rows does not carry it.

```odin
List      :: struct {count, cursor: int, scroll: f64} // cursor -1: none
List_Spec :: struct {row_height, pad: f64, wrap: bool} // pad: free space above and below the rows
Move      :: enum u8 {Up, Down, Home, End}

list_reset  :: proc(l: ^List, count: int, cursor := 0)
list_height :: proc(s: List_Spec, count: int) -> f64 // the height to pass to place
list_row    :: proc(l: List, s: List_Spec, box: Rect, i: int) -> (row, visible: Rect, ok: bool)
list_at     :: proc(l: List, s: List_Spec, box: Rect, x, y: f64) -> int // -1: none
list_part   :: proc(l: List, s: List_Spec, box: Rect, disabled: []bool, x, y: f64) -> Part // row + 1; 0 if none or disabled
list_move   :: proc(l: ^List, s: List_Spec, box: Rect, disabled: []bool, m: Move) -> (changed: bool)
list_hover  :: proc(l: ^List, s: List_Spec, box: Rect, disabled: []bool, x, y: f64) -> (changed: bool)
list_scroll :: proc(l: ^List, s: List_Spec, box: Rect, down: f64) -> (changed: bool)
```

- `disabled` is borrowed for the call. Rows beyond its length are enabled, so `nil` means all are.
- Down with no cursor goes to the first enabled row, Up to the last. A cursor at or above `count` goes to the last enabled row.
  Without disabled rows and without `wrap`, this equals Emaki `list_nav.step_index`.
- Disabled rows are skipped. At the end, `wrap` continues at the other end; otherwise the cursor stays.
- If every row is disabled, nothing moves.
- `list_move` scrolls the row fully into view. Scroll stays within `0 ..= max(list_height - box.h, 0)`.
- Rows span the full box width and are clipped to the padded interior. A disabled first row can hold the initial cursor;
  a consumer with disabled rows starts with `list_reset(&l, n, -1)` and one `.Down`.

### 5.5 Use

```odin
want := [2]f64{264, popup.list_height(SPEC, n)}
placed, ok := popup.place(trigger, want, {0, 0, m.width, m.height}, {gap = 4, inset = 8, scale = m.scale})
menu, err := popup.open(&h.popups, {id = MENU, rect = placed.rect, policy = MENU_POLICY, focus = FOCUS_FILTER, claim_press = true})

// pointer hook
part: popup.Part
if popup.hit(&h.popups, e.x, e.y) == menu {part = popup.list_part(h.list, SPEC, h.box, nil, e.x, e.y)}
r := popup.pointer(&h.popups, {kind = popup.Pointer_Kind(e.kind), x = e.x, y = e.y, part = part})
```

`Pointer_Kind` has the same order as `window.Pointer_Kind`. `popup` cannot check that without importing `window`, so hosts should
map with an explicit switch or assert it.

## 6. Package boundary

- `popup` imports only `core:math`. It must not import `ui`: hosts such as the Bukko reader do not use a `ui.Window`, and `ui`
  uses f32 rectangles.
- Nothing in production Gekko imports `popup`.
- Key codes stay with hosts (section 11). `window` is unchanged.
- The three files could be separate packages, but `list_part` returns a `Part` and all share `Rect`. Splitting removes no import.

**Ownership.** One `Owner` per window, on the window's thread, at a stable address. It is a plain value, so tests and
`claims_key` may copy it. It borrows only `disabled`, for one call. It allocates nothing and has nothing to release.

## 7. Files

| Path | Change |
| --- | --- |
| `popup/place.odin`, `popup/owner.odin`, `popup/list.odin` | Add, as section 5 |
| `popup/place_test.odin`, `popup/owner_test.odin`, `popup/list_test.odin` | Add |
| `popup/Place.lean`, `popup/PlaceDriver.lean` | Add |
| `popup/owner.qnt`, `popup/replay/main.odin` | Add |
| `popup/consumer/main.odin` | Add: a headless nested menu through the public API |
| `popup/check.py` | Add |
| `mise.toml`, `README.md`, `ODIN-PACKAGES.md` | Task, boundary checks, short documentation |

Checked prototypes of the Lean file, the Quint model and all three Odin files are in the shared notes under
`notes/gekko-popup/prototype`. They are a starting point, not a deliverable. They keep helpers public, lack `"contextless"`, lack
`live`, `hit`, `set_policy` and `set_rect`, and give `close` an extra `reason` argument.

## 8. Lean and Quint

**Lean, `popup/Place.lean`,** over `Int`, meaning device pixels after `dn` and `up`. The prototype proves all of these:

- `main_inside`, `cross_inside`, `size_spec`: I1 for every side, flip and alignment.
- `main_clear` with `spot_disjoint`: a result that is not clamped is exactly at `a1 + gap` or `a0 - gap - size`, so it does not
  overlap the anchor.
- `main_prefers`, `main_clamped_only`: a fitting preferred side is always used, and clamping needs every allowed side to fail.
- `always_above_is_highlight_popover`, `to_fit_below_is_library_menu`: the two shipped Bukko rules are instances of this one.

Lean does not cover f64 conversion, `scale = 0`, or the Odin code. `PlaceDriver.lean` ties the code to the proof with rows:

```text
ROW main a0= a1= lo=8 hi= want= gap= after= flip= | pos= size= after= fit=
ROW cross a0= a1= lo=8 hi= want= align= | pos= size=
```

Values: `a0` in -30, 0, 8, 40, 90, 120; `a1 = a0` or `a0 + 10`; `hi` in 60, 100; `want` in 1, 20, 52, 200; `gap` in 0, 4; both sides; all
flips; all alignments. That is 1152 main rows and 288 cross rows. `flip` is 0, 1, 2 for To_Fit, Always, Never and `after` is 0 or
1. The Odin test calls public `place` at scale 1, once as Below/Above and once as Right/Left.

**Quint, `popup/owner.qnt`,** models the stack, press state, held keys and focus. Layer `k` covers point `k`; point 9 is outside.
Serials stop at 6. It also records what the content and the popups each believe, so the invariant is independent of the
transition code. `safe` requires:

- the content gets a release exactly when it got the press, for pointer and keys;
- a release whose press a popup took is consumed;
- while something is open, no press reaches the content;
- focus is the original one whenever the stack is empty and not ended;
- Escape is consumed and closes at most one layer;
- a dismissing popup is chosen at most once; depth is at most 4; serials increase up the stack.

Directed runs: `menuPressRun`, `outsideRun`, `escapeRun`, `chordRun`, `replaceRun`, `heldPressRun`, `blurRun`. The replay drives public
procedures from the recorded action, with layer `k` at `{k, 0, 1, 1}` and points at `x + 0.5`. After each step it compares the
serial of every layer, painted flags, press state and part, held codes, ended, and every field of `out`.

The model leaves out wheel, hover, drags, `other`, `activate`, `text`, composition, repeats, `Hide`, `Resize` and openings
refused for bad arguments or parents. The tests cover those.

### Evidence so far

Measured in scratch on 2026-12-24, at this design's rules:

- 400,000 random cases: `place` equals the popover, library menu, Bento and chart rules within 1e-9. The Bento and chart cases
  used boxes that already fit the window. It also equals the Rust More popup rule, including its side, for anchors that reach the
  safe area; beyond it Rust can name another side, because it checks one bound. I1, I2 and whole pixels held at scale 0, 1, 1.5, 2 and 3.
- 3000 random traces of 60 steps for each of three seeds satisfy `safe`. The model reaches four layers, a choice and a kept layer.
- `safe` first missed a release leaking after a close. It now rejects five deliberately broken models: no swallow on close, no
  swallow outside, focus from the top layer, no held keys, and no claimed press. Keep the two `popup…` history variables.
- 60,000 random owner sessions and the consumer scenarios pass on the Odin prototype.

This is evidence for the rules. It is not a test of the implementation, which must pass the gate below.

## 9. Acceptance tests

Expected values come from this document or are worked out in the test, never from the code under test. Tolerance is 0 unless
stated.

### `popup/place_test.odin`, 5 tests

1. `place_hand_values`: the table. Safe area `{0, 0, 300, 200}`, gap 4, inset 8, scale 0, Below, Start, To_Fit unless stated.

| Anchor | Want | Change | Result | Side, fit |
| --- | --- | --- | --- | --- |
| 100,20,40,20 | 80x60 | | 100,44,80,60 | Below, Preferred |
| 100,20,40,20 | 80x60 | Center | 80,44,80,60 | Below, Preferred |
| 100,20,40,20 | 80x60 | End | 60,44,80,60 | Below, Preferred |
| 100,20,40,20 | 80x60 | Left | 16,20,80,60 | Left, Preferred |
| 280,20,20,20 | 80x60 | Right | 196,20,80,60 | Left, Flipped |
| 100,150,40,20 | 80x60 | | 100,86,80,60 | Above, Flipped |
| 100,150,40,20 | 80x60 | Never | 100,132,80,60 | Below, Clamped |
| 100,90,40,20 | 80x120 | | 100,72,80,120 | Below, Clamped |
| 100,90,40,20 | 80x120 | Always | 100,8,80,120 | Above, Clamped |
| 0,0,10,10 | 500x500 | | 8,8,284,184 | Below, Clamped |
| -500,-500,10,10 | 80x60 | | 8,8,80,60 | Below, Clamped |
| 100.3,50.2,20.1,10 | 41x30 | Center, scale 1 | 90,65,41,30 | Below, Preferred |
| 100.3,50.2,20.1,10 | 41x30 | Center, scale 2 | 89.5,64.5,41,30 | Below, Preferred |
| 100.3,50.2,20.1,10 | 41x30 | Center, tolerance 1e-9 | 89.85,64.2,41,30 | Below, Preferred |
| 100,20,40,20 | 80x60 | safe 0.3,0.3,120,99.5, gap 0, inset 0, scale 2 | 40,39.5,80,60 | Below, Clamped |

2. `place_rows_match_lean`: keys are enumerated in Odin, independently of the driver. A missing, extra or duplicate row fails and
   names the key.
3. `place_matches_consumer_rules`: at least 20,000 seeded cases against restated copies of the five consumer formulas, with the
   options from section 10 and the case limits named in section 8. For charts use Right, Always, gap 6, inset 8. Copy the formulas, not consumer code. Count each `Fit` and require all three.
4. `place_refuses_bad_input`: NaN and both infinities in every field; negative extents, gap, inset and room; scale -1, 0.2 and 17;
   inset 100 in the area above; `min_room` one point too large, and exactly equal, which succeeds.
5. `place_holds_at_every_scale`: seeded I1, I2 and whole pixels at scale 0, 1, 1.5, 2 and 3, tolerance 1e-6 points.

### `popup/owner_test.odin`, 9 tests

1. `trigger_release_never_leaks`: Down passes, `open` with `claim_press`, Up is consumed. Without the claim: `Press_Held`.
2. `outside_press_follows_policy`: Consume, Pass and Keep, each checked on Down, Drag and Up. Also a passing layer above a
   consuming one, a passing one above a kept one, and a press in a lower layer.
3. `choice_runs_once`: Release and Press; release on another part, layer or outside; before paint; after `set_rect`. A nested
   dismissing menu closes both layers and returns the first saved focus. A dismissing layer above a layer without `dismiss`
   closes alone. After a `Press` choice, the release is still consumed.
4. `keys_keep_their_owner`: held Escape after closing; D opens a menu, then its repeat and release are swallowed; a content key held
   while a popup opens gets its release but no repeat; an arrow repeat reaches the same popup but not its replacement; a code
   above 255.
5. `escape_chord_other_and_text`: every policy value, `owned`, `composing`, Return repeats with and without `text`.
6. `wheel_and_hover`: every `Wheel` value, Move over passing and consuming stacks, Enter and Leave.
7. `interrupts_replace_and_end`: each interrupt with and without `stay`; `replace` inherits focus and restores nothing; after `end`
   an opening is `Ended`.
8. `refusals_change_nothing`: every `Open_Error`, stale tokens in every procedure. Compare the whole `Owner` before and after.
9. `random_sessions_keep_every_owner`: at least 10,000 seeded sessions of 60 steps against a separate model of what the content
   saw. Assert I3, I4 and I6 and that `claims_key` equals `key(...).consumed` without changing the owner. Require minimum counts
   for openings, both kinds of choice, passed releases and Escape closings.

### `popup/list_test.odin`, 4 tests

1. `list_geometry`: seven rows of 28, pad 6, box `{8, 8, 184, 184}`. Height 208. End scrolls to 24 and row 6 is `{8, 158, 184, 28}`.
   y 14 is row 0 at scroll 0; y 13.9 is none.
2. `list_moves_and_wraps`: both ends, with and without `wrap`; no cursor; stale cursor; empty list.
3. `list_skips_disabled_rows`: rows 0 and 2 of four disabled. From 0: Down gives 1, 3, 1; then Up gives 3. `list_part` is 0 on row 0
   and 2 on row 1. All disabled: no change.
4. `list_matches_list_nav`: counts 0 to 4 and cursors -1 to 6 against a restated `step_index`.

### Consumer

`popup/consumer/main.odin` imports only `core:fmt`, `core:os` and `..`. It opens a menu from a press, opens a nested menu by key, chooses a
nested row by click and checks that the content saw neither release. It prints `CONSUMER ok=1 depth=0 focus=7` and exits 0.

### Mutation controls

Each runs on a private copy, passes unchanged first, then must fail the named test in its assertions, not in compilation.

| Name | Change | Must fail |
| --- | --- | --- |
| `one-bound` | `fits` drops `p + size <= hi` | `place_hand_values` |
| `flip-ignored` | `Always` clamps on the preferred side | `place_hand_values` |
| `unsnapped-safe` | `hi` uses the unrounded edge at scale 2 | `place_hand_values`, last row |
| `leaked-release` | a closing layer that holds the press sets None instead of Swallow | `choice_runs_once` |
| `lost-draft` | `Keep` is treated as `Consume` | `outside_press_follows_policy` |
| `leaked-repeat` | the held bit is never set | `keys_keep_their_owner` |
| `top-focus` | a multi-layer close returns the top layer's focus | `choice_runs_once` |
| `unpainted-choice` | `needs_paint` is ignored | `choice_runs_once` |
| `missing-row` | one row removed from a copy of the Lean output | `place_rows_match_lean`, naming the key |
| `corrupt-trace` | one press state changed in a copied trace | replay, naming the step and field |

### Mise task

Add after `verify:region-blur`, and add `"verify:popup"` to `[tasks.test] depends`:

```toml
[tasks."verify:popup"]
description = "Verify anchored popup placement, event ownership and row selection: Lean rows, Quint replay, checked and speed tests, consumer and mutation controls"
depends = ["build:raven"]
run = "python -B popup/check.py"
```

In `[tasks."verify:packages"]`, append `--portable popup` to the `darwin_imports.py` line and add:

```sh
production_deps popup --forbid gpu --forbid metal --forbid window --forbid ui --forbid bridge --forbid text
production_deps popup/consumer --require popup --forbid gpu --forbid metal --forbid window --forbid ui --forbid bridge --forbid text
```

`popup/check.py` follows `region_blur/check.py`: unique `.raven/popup-check.*` evidence, private run directory, a log and exit code for
each command, `manifest.json`, exact test counts, and unchanged sources at the end. Steps:

1. Tools, and imports: production files only `core:math`, consumer as listed above.
2. `raven lean prove popup/Place.lean` with the axiom audit, then the rows. Require 1440.
3. `raven quint check`, the 7 directed runs as traces, and 100 random traces of 60 steps with seed 12345 through
   `RAVEN_RUNNER=popup/replay`. Then `quint run --invariant safe` with seeds 17, 101 and 2026, 3000 samples each.
4. Three reachability checks that must report a violation: `noChoice`, `noNested`, `noKeep`.
5. Tests in `none` and `speed` with `-vet` and the memory flags of `region_blur/check.py`, then the consumer in both.
6. The 10 mutation controls.

Independent commands may run at the same time, at most four, each with its own output path. Do not drop a check to save time.

## 10. Migration table

For later slices, one consumer at a time. "Keep" tests must pass unchanged unless a change is named.

| Consumer | Deletes | Keeps | Tests that must still pass |
| --- | --- | --- | --- |
| Bukko `highlight_popover/geometry.odin` | `slide`, `place`, `EDGE_PAD`, `ANCHOR_GAP`, `inside`; `proofs/Placement.lean` | pick, layout, wrap, tints, `state.odin`, `popover.qnt` | the 8 pure tests. `popover_place_stays_inside` calls the new `place`. The `unclamped` mutant moves to Gekko. |
| Bukko `reader_window/popover*.odin` | `Pop_Press.swallow`, `escape_held`, the outside, wheel and chord branches of `popover_input.odin`; the preview in `pop_equivalent` | click detection, parts, editor, storage writes, drawing. The host calls `set_policy` after each state change. | all in `popover_test`, `popover_native_test`, `popover_gpu_test`, `popover_replay_test`, `library_app/cmd/popover_test`; `verify:highlight-popover` |
| Bukko `reader_window/direction_menu.odin`, `reading_direction/flow.odin` | `Flow_Press`, `flow_panel` arithmetic, `escape_held`, Blur in `menu_key` | V, H and C keys, flow rules, drawing | the four `direction_menu_*` tests, `direction_menu_pixels`, `verify:reader-direction`, `verify:reading-direction` |
| Bukko `library_menu` | `Box`, `place`, `row_box`, `row_at`, `hover`, `reveal`, `press`, `key`, `scroll_by`, `painted`; `proofs/Place.lean` | items, actions, subject check. The host rounds wheel steps to a point if it wants today's feel. | its 6 tests with two edits: Escape with `repeat` no longer closes, and wheel rounding is tested in the host. `menu.qnt` shrinks to items and subject. |
| Bukko `library_window/modal.odin`, `menu.odin` | `modal_swallow`, `modal_up`, the one-slot rule, `inside` | IME session exchange, palette, clipping, drawing | `library_menu_test`, `modal_test`, `verify:library-menu`, `verify:preferences-panel`, `test:library-window` |
| Bukko `reader_window/connections.odin` | `Conn_Press`, panel arithmetic, `conn_in` | inspector model, tickets, text | `connections_test`, `verify:reader-connections` |
| Bukko `canvas_window/pane.odin` | selector dismissal and gesture swallowing | rows of unequal height, filter, focus order | the 7 tests in `pane_test`, `pane_acceptance_test`, `test:canvas-window` |
| Bukko `library_window/controller/side_pane.odin` | optional: the overlay's outside press | docking, focus cycle | `side_pane_test`, `verify:left-pane` |
| Emaki `bento_view/interaction/route.odin` | the placement lines of `view_tooltip` | text measuring, hover rules | `tooltip_test`, `verify:bento-view` |
| Emaki `list_nav` | nothing now. `step_index` could later become `list_move`. | IME routing, activation rule | `verify:list-nav` |
| Emaki `charts/tooltip.odin`, `hop`, `mac/hop_route`; Bukko `popups`, tag picker | nothing: f32 parity with Rust, inline labels, or a different kind of object | all | all |

Options that reproduce today's behaviour. Policy fields not listed keep their zero value.

| Popup | Placement | Policy |
| --- | --- | --- |
| Highlight, viewing | Above, Center, Always, gap 6, inset 10; `safe` starts below the find strip | outside Pass, chord Close_Pass, wheel Close_Pass, stay all |
| Highlight, editing | same | outside Pass, or Keep with chord Consume if text is unsaved; escape Report; chord Close_Pass; stay all; text |
| Highlight, confirming | same | as viewing, with escape Report |
| Direction menu | point at body + 8, Never | outside Pass, chord Close_Pass, wheel Pass, stay Resize, dismiss |
| Library menu | Below, gap 4, inset 8, `min_room` 184x184 | activate Press, needs_paint, dismiss |
| Settings dialog | its own rectangle | outside Keep, escape Report, stay all, text. On `blocked`, the panel decides. |
| Connections | Above the button strip, End, Never, gap 4, inset 4; the host first limits the height to the window minus 40 | chord Pass, other Pass, stay all |
| Canvas selector | its own rectangle | chord Pass |
| Bento tooltip | Below, Always, gap 4; no owner | none |
| Rust More popup, when ported | Right, To_Fit, gap 10, inset 12 | product decision |

One visible change to review then: reader popups swallow the repeat and release of every consumed key, not only Escape.

## 11. Gekko gaps and duplicated code

Gaps, not solved here:

- **No window-hide hook.** `window.Hooks` (`window/types.odin:152`) reports hiding only as `focus(false)`. Hosts call
  `interrupt(.Blur)`; `.Hide` waits for a hook such as `visibility: proc(w: ^Window, user: rawptr, visible: bool)`.
- **No names for macOS key codes.** Each host defines its own `KEY_` constants. A table belongs in `window`.
- **No accessibility role for popup rows** in `accessibility`.
- **No shared rounded or shadowed panel drawing.** `region_blur` covers only frosted content.

Seen more than once in Emaki and Bukko:

- half-open rectangle tests: `hp.inside`, `conn_in`, `ctl.inside`, `in_box`, `inside_f`, `pane_hit`, charts `contains`;
- held-key latches: `hop_route.Own`, `Find_Keys.escape_held`, `Popover.escape_held`, `flow.escape_held`;
- cursor stepping: `list_nav.step_index`, `picker_command`, `pane_move_cursor`, `set_cursor`, `library_menu.key`;
- IME session hand-over around a popup: `pop_text_begin`, `host_modal_reset`. This belongs to the `gekko-text-field` slice.

## 12. Implementation steps

1. Read this file, `region_blur/check.py` and `region_blur/replay/main.odin`. Copy the prototypes from the notes.
2. Write `popup/place.odin`. Make helpers private and everything `"contextless"`. Write tests 1, 4 and 5.
3. Add `popup/Place.lean`. Run `.raven/raven lean prove popup/Place.lean`. Do not weaken a theorem to make it pass.
4. Write `PlaceDriver.lean` with the values in section 8, then tests 2 and 3. The rows path comes from `POPUP_PLACE_ORACLE`.
5. Write `popup/owner.odin` from the tables in 5.3. Where a prototype and a table differ, the table wins; report it.
   Implement `claims_key` by running `key` on a copy.
6. Write the 9 owner tests. Write expectations from the tables before running them.
7. Add `popup/owner.qnt`. Run typecheck, the directed runs and `safe`, and re-check the five broken models of section 8 once.
8. Write `popup/replay/main.odin` with exact field checks, as in `region_blur/replay`. Map model `report` to `escape`, `paint` to
   `needs_paint`, `stay` to `{.Blur}`, and `err` to the `Open_Error` ordinal. A field the replay does not know is an error.
9. Write `popup/list.odin` and its 4 tests.
10. Write the consumer.
11. Write `popup/check.py`, then the mise changes. Each mutation anchor must occur exactly once.
12. Add a short "Popups" section to `README.md` after "Region blur", and a paragraph on the boundary to `ODIN-PACKAGES.md`.
13. Run `verify:popup`, `test:ui`, `test:layout` and `verify:packages`. Update the status line above. Report any check that did not run or
    failed.

## 13. Left open

- **Adoption** in Emaki and Bukko, section 10.
- **Type-ahead, submenu hover delay, press-drag-release menus**: no consumer has them.
- **Rows of unequal height**: only the canvas pane needs them, and it keeps its own list.
- **Shrinking to the space beside the anchor** instead of covering it: every consumer clamps today.
- **Trackpad momentum** after a popup closes can still scroll the content. No consumer handles it.
- **Animation, arrows and shadows** stay with consumers. `Placed.side` and `fit` are enough to draw an arrow.
- **Live AppKit delivery** is not tested. The package has no native code; the adopting slices test their hosts.
