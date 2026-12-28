# Accessibility with text input, a canvas tree, longer file filters

Base `1996114`. The joined run passed the native bridge and canvas tests, the file-sheet presenter fixture, and all four mutation controls. Live VoiceOver acceptance remains open.
## 1. Gap in the current code

| Gap | Evidence |
|---|---|
| Bridge and text client exclude each other, in both orders | `native_attach` gives the view a runtime subclass (`accessibility/view_darwin.odin:195`) that declares no protocol. `ime.slot_ptr` asks `class_conformsToProtocol` for the object's own class (`ime/appkit.odin:125`), which ignores superclasses. So `ime.attach` returns `Not_Installed`; if the session was bound first, `bound_session` turns nil and typing silently stops. `window/classes.odin` already copies protocols to its alpha subclass for this reason. |
| A press does not wake a sleeping window | `element_press` (`accessibility/element_darwin.odin:36`) only fills a queue that the host polls with `next_press`. |
| No tree for moving content | `publish` takes at most 64 elements (`MAX_ELEMENTS`) and `native_publish` recreates every native object for each generation, so a scroll step rebuilds everything and VoiceOver loses its element. No value text, no action but press. |
| 32 file extensions | `dialogs/file_sheet/state/state.odin:21`. |

Bukko today: `odin/canvas_window` paints cards through a pan and zoom camera and publishes nothing; its names stay in `card_elements`. `odin/library_window/picker_sheet.odin` sends 19 extensions; its tests assert `<= 32`, which stays true.
## 2. User journeys

1. A window has a text editor and buttons. VoiceOver reads the buttons, typing and composition still work, and a press on a button acts at once although the window was idle.
2. On a canvas of cards VoiceOver reads each visible card's name and value, presses it or opens its menu. While the canvas pans or a card moves, VoiceOver stays on the same element and its frame follows.
3. An import sheet offers all code and document types.
## 3. Invariants

- **I1** Attaching or detaching the bridge never changes what `ime.bound_session(view)` returns, in either order.
- **I2** An accepted press or action calls the wake once, after it was queued. A refused one never does.
- **I3** While the wake runs, every bridge and canvas call is refused, so the pressed native object cannot be freed under its own method.
- **I4** One live node has at most one native object, kept through every update, move and camera change. Removal revokes it for good; adding the same id again makes a new object.
- **I5** `canvas_next_action` never returns an action for a node that was removed (also if its id was reused), was disabled, or no longer offers that action.
- **I6** No canvas call from the host creates a native element object. They are created when an assistive client asks.
- **I7** A failed call changes nothing.
## 4. Packages and public API

- `accessibility/nodes` (new, portable, imports `core` and `base` only): store, camera arithmetic, visibility, order, action queue. Portable tests cover these decisions without AppKit.
- `accessibility`: the native side. No import of `ime` or `text`; the text protocol is found by name.
- `file_sheet/state`: `MAX_EXTENSIONS :: 64`; `file_sheet.MAX_EXTENSIONS :: st.MAX_EXTENSIONS` becomes public. `tests/file_sheet/check.py` compares the public names exactly, so its `PUBLIC_DECLS` gains this one name.

```odin
// accessibility. Everything is main thread only; false or .Not_Ready otherwise.
Press_Wake :: #type proc(user: rawptr)
wake_on_press :: proc(b: ^Bridge, call: Press_Wake, user: rawptr) -> bool // nil call: off

MAX_CANVASES :: 4 // per bridge
Canvas :: distinct [...]u64 // opaque like Bridge; stable address from attach to detach

// Aliases of the types in accessibility/nodes:
Canvas_Role   :: enum u8 {Group, Button, Text, Image, Link}
Canvas_Action :: enum u8 {Press, Show_Menu}
Canvas_Rect   :: struct {x, y, width, height: f64} // top-left origin
Canvas_Camera :: struct {x, y, scale: f64}
Canvas_Node :: struct {
	id: u64, parent: u64, // id not 0; parent 0: the canvas
	role: Canvas_Role,
	name, value: string, // copied; name required
	frame: Canvas_Rect, // content units
	order: i64, // reading order among siblings; ties by insertion
	actions: bit_set[Canvas_Action; u8],
	disabled, selected: bool,
}
Canvas_Event :: struct {id: u64, action: Canvas_Action}
Canvas_Error :: enum u8 {None, Not_Ready, Invalid, Full, No_Parent, Fixed_Field, Has_Children, Unknown, Allocation}

canvas_attach      :: proc(c: ^Canvas, b: ^Bridge, name: string, viewport: Canvas_Rect, capacity: int, allocator := context.allocator) -> Canvas_Error
canvas_detach      :: proc(c: ^Canvas) -> bool
canvas_set_view    :: proc(c: ^Canvas, viewport: Canvas_Rect, camera: Canvas_Camera) -> Canvas_Error
canvas_put         :: proc(c: ^Canvas, node: Canvas_Node) -> Canvas_Error // insert or update
canvas_remove      :: proc(c: ^Canvas, id: u64) -> Canvas_Error
canvas_begin_pass  :: proc(c: ^Canvas) -> bool // marks nodes put from here on
canvas_end_pass    :: proc(c: ^Canvas) -> (removed: int, ok: bool) // drops nodes not put since begin
canvas_commit      :: proc(c: ^Canvas, settled := true) -> bool // tells assistive clients
canvas_next_action :: proc(c: ^Canvas) -> (Canvas_Event, bool)
```

**Limits.** Capacity 1..4096, name and value 4096 bytes each, depth 8, 16 queued actions, coordinates within ±1e9, scale in (0, 1e6]. Text is valid UTF-8 without NUL. Sizes are positive and finite.

**Geometry.** View rectangle = `viewport.xy + (frame.xy - camera.xy) * scale`, size times scale, viewport in view points. The initial camera is `{0, 0, 1}`. A node is visible when its rectangle and the viewport overlap with positive area. The reported frame is that overlap, converted to the screen at query time; it is empty for a node out of view. Only visible nodes are listed or hit. The host must make groups enclose their children. An out-of-view group hides its descendants.

**Parent and role are fixed** for the life of a node (`Fixed_Field`), and a parent must be a live group. So there can be no cycle and depth is settled at insertion. `canvas_remove` refuses a group with children. A put marks the node and its ancestors, so an unmarked group has only unmarked descendants and `canvas_end_pass` may drop them in any order.

**Reading.** Button, Link, Image and Group give `name` as label and `value` as value when not empty. Text gives `value` when not empty, with `name` as label; otherwise `name` is its value and it has no label, like the existing `.Text`.
## 5. Cost

`canvas_set_view` is constant and touches no node: frames are computed when asked. `canvas_put` costs the bytes compared or copied plus at most 8 ancestors; an equal put only marks the node in an open pass. Withdrawing an action checks at most 16 queue entries. `canvas_commit` posts at most one layout, one selection and 8 value notifications. `canvas_begin_pass` is constant (a pass number). `canvas_end_pass` walks the capacity: call it when the model changed, not for a pan. A query by an assistive client walks the capacity and sorts the matches. During a pan call `canvas_commit(c, settled = false)`, which posts nothing and keeps the debt, then once with `true`.
## 6. Ownership and failure

- `Canvas_State` holds `self` (a copy is refused), its bridge, allocator, the store, the lazy root object and the attachment token. The store allocates its slots and id index once in attach; later only text is allocated. Put clones both texts before it changes the slot; on failure the clones are freed and `.Allocation` returned.
- A slot owns one retained native object or nil. The object's state holds the canvas pointer, slot index and serial; removal clears the pointer, then posts `AXUIElementDestroyed`, then releases. An assistive client may keep a revoked object: it answers with nil, empty lists, zero frames and false.
- Serials come from a counter that never repeats within a canvas. A queued action stores id and serial; dequeue skips entries that fail I5.
- `canvas_detach` revokes and frees everything. `detach` of the bridge first detaches its canvases, because it runs in the close hook, where a refusal would leave dangling objects. A later `canvas_detach` returns false. `invalidate` does not touch canvases.
- `user` of the wake is borrowed until `detach` or the next `wake_on_press`. `detach` clears it.
- `native_attach` adds `NSTextInputClient` to its subclass when any class from the original upwards adopts it. A refused `class_addProtocol` fails the attach through the existing cleanup.
## 7. What callers must do

- Wake: `wake_on_press(&b, proc(user: rawptr) {window.request_display((^App)(user).window)}, app)`, then drain `next_press` and `canvas_next_action` in the draw hook. A host that rests outside drawing signals its `window.Waker`. The wake must not close the window or call the bridge (I3 refuses it, including a `detach` from a close hook).
- Bukko: attach one canvas, put each card in world units, call `canvas_set_view` whenever the camera moves, and use a pass after a graph change. Ids must be stable per card, not list positions.
- Existing callers of `publish`, `next_press` and `file_sheet` change nothing.

## 8. Files

New: `accessibility/nodes/nodes.odin`, `accessibility/nodes/nodes_test.odin`, `accessibility/canvas_darwin.odin` (API, commit), `accessibility/canvas_element_darwin.odin` (native class), `accessibility/canvas_test.odin`, `accessibility/wake_test.odin`, `tests/accessibility/coexist/coexist_test.odin`, `tests/gekko_ax/check.py`.
Changed: `accessibility/bridge_darwin.odin`, `element_darwin.odin`, `view_darwin.odin`, `dialogs/file_sheet/state/state.odin`, `dialogs/file_sheet/file_sheet.odin`, `tests/file_sheet/state/state_test.odin`, `tests/file_sheet/fixture/main.odin`, `README.md`, and the public-package import list in `tests/consumer_gaps/consumer/consumer_test.odin`.

No Lean or Quint: the only state rule beyond the existing press model is I5, one serial comparison that a direct test covers.

## 9. Tests, expected values worked out by hand

| Test | Expectation |
|---|---|
| `coexist`: `ime.install_new_class` over NSView, bridge first, then `ime.attach`; and the reverse; then detach the bridge | `None`; `bound_session` is the same session before, during and after; native composition and `insertText:replacementRange:` reach it with the bridge attached. A plain NSView does not gain the protocol. |
| `wake`: enabled button, disabled button, 17 presses | 1 call and the event already queued; 0 calls; 16 calls, the 17th refused. `publish`, `next_press` and `detach` inside the wake return false. No wake set: as before. |
| `nodes` geometry: viewport {100,50,200,100}, camera {10,20,2}, node {20,30,40,10} | view rectangle {120,70,80,20}. Camera x = 60 gives x = 20..100: touching the viewport edge is not visible; x = 59 gives 22..102, reported as {100,70,2,20}. |
| `nodes` identity: queue press on 7, remove 7, put 7, dequeue | nothing; a new press on 7 is delivered |
| `nodes` pass: group 1 with 2 and 3, node 4; pass puts only 2 | 2 removed (3 and 4), 1 stays |
| `nodes` failure: allocator failing at each successive allocation | the error, the old node unchanged, no leak |
| `nodes` limits: 0, 4096 and 4097 capacity, depth 8 and 9, NaN, scale 0, role or parent change, group removal | the named error, state unchanged |
| `canvas` native: put, query, move, pan, query | same object pointer, new frame; after removal a retained object is inert |
| `canvas` with `publish` elements on one bridge; feeding the returned children back through `setAccessibilityChildren:` | both listed once |
| `canvas`: bridge `detach` with a live canvas | true; retained objects inert; `canvas_detach` false |
| `file_sheet`: 48 distinct extensions reach the panel in order; 64 accepted, 65 `Invalid` | counts from the contract, not from the constant |

Mutation controls, each on a private copy, each must fail the named test: (a) drop the `class_addProtocol` call: `coexist`; (b) ignore the serial at dequeue: `nodes` identity; (c) call the wake before queueing: `wake`; (d) `MAX_EXTENSIONS :: 47`: state test.

## 10. Task (goes into the notes; `mise.toml` is not edited here)

```toml
[tasks."verify:gekko-ax"]
description = "Verify the accessibility bridge beside text input, the press wake, the canvas tree and the file sheet limit, with mutation controls"
depends = ["build:raven"]
run = "python -B tests/gekko_ax/check.py"
```

Add it to `[tasks.test] depends` and to the `wait_for` of `verify:window-text`. In `verify:packages` add `--portable accessibility/nodes` to the `darwin_imports.py` line, `--require accessibility/nodes` to the `accessibility` line, and `production_deps accessibility/nodes --forbid window --forbid gpu --forbid metal --forbid ui`.

## 11. Instructions

1. `state.odin`: 64. Export the constant. Add the tests: literal 48, 64 and 65 in `state_test.odin`; in the fixture raise `Panel.ext` from 8 to 64 entries and add the 48-entry case to `validation`, cancelled with `baseline` afterwards.
2. `view_darwin.odin`, `native_attach`: before `objc_registerClassPair`, walk `s.original` and its superclasses with `class_conformsToProtocol`; on a match add the protocol and fold the result into `ok`.
3. `bridge_darwin.odin`: add `wake`, `wake_user` and `canvases: [MAX_CANVASES]rawptr` to `Bridge_State`; add `wake_on_press`. Put the call in one private `wake_host(b)` that sets `busy`, calls, and clears it. `element_press` calls it after `submit_press` returned true.
4. `element_darwin.odin`: split the conversion out of `element_frame` as `view_rect_to_screen(view, x, y, width, height)`. Same results.
5. Write `nodes`: slots, free list, `map[u64]i32` reserved at init (look the key up after each insertion to detect a failed one), pass number, serial, dirty flags, 8 pending value ids, queue. Export procedures over a `Store`; a visitor-free `children(store, parent, out)` fills caller storage sorted by order, then serial.
6. Write the native class `GekkoCanvasElement` after the pattern of `element_class`: role, label, value, enabled, selected, parent, frame, children, hit test, press, show menu, selector-allowed (only offered actions), dealloc. Node objects are made in `children` and hit test only. The root is a Group whose frame is the viewport. Hit test goes through siblings in reverse order and descends into groups.
7. Wire the view: `view_children` and `view_navigation` append each canvas root after the published elements. `foreign_list` must also drop objects of the new class with this attachment. Canvas calls require `bridge_ready`.
8. Notifications: attach and detach post `AXLayoutChanged` on the unignored ancestor. Commit posts on the root, and `AXValueChanged` only for nodes that have an object.
9. Tests as in section 9. The coexistence test lives under `tests/`, because `accessibility` must not import `ime`, and a consumer compiles the test files of packages it imports. Leave `tree_test.odin` and the press tests alone: `tests/consumer_gaps/check.py` counts them.
10. `check.py`: follow `tests/consumer_gaps/check.py` (`check_modes`, `gate_verdicts`, `shared_build`); build each package once, select tests at run time, run independent parts concurrently, and use exact test counts.
11. After every edit run the type check, at the end the safety check. Notes: which behaviour each test proves, the section 10 lines, and "written, checked by the compiler, not run".

## 12. Gekko gaps and later adoption

- A real VoiceOver session needs a person. Adoption in Bukko is a Bukko slice.
- Text ranges for the editor (VoiceOver reading by word or line), sliders, focus set by VoiceOver, custom actions, and scrolling an element into view on request. Nodes out of view are not listed.
- `ime` keeps its exact-class check; another library that subclasses the view would meet the same problem.
