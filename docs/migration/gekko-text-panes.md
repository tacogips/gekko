# Several text panes in one window

Slice `gekko-text-panes`, base `412741f`. The pane API, IME gate and window integration are implemented.
A *pane* is one editor's area inside a window; the *root* is the window's own view
(`window.Native.view`); a *client* is the code that owns an editor and its `ime.Session`.

## 1. Baseline

| Fact | Evidence |
| --- | --- |
| A view holds one session. A second `attach` is refused. | `ime/appkit.odin:142` (`attach`, `.View_Bound`) |
| Only `text_field.Slot` can exchange the client of a view, and only for `text_field.Field`, which holds at most 16 KiB. | `text_field/slot.odin:100` (`slot_swap`), `text_field/field.odin:17` |
| All clients of one view share one `NSTextInputContext`. After a swap, a message meant for the old editor is delivered to the new one. The slot relies on `discardMarkedText` to prevent this and cannot detect a late message. | `slot_swap` detaches, discards, attaches the next field; `ime/appkit.odin` looks the session up by view in every entry point |
| An unfocused session has nothing that refuses edits. `Route.permit` is the client's own and optional. | `ime/route.odin:47`, `:98` |
| Candidate rectangles are not clipped to what is visible. A field clamps into its own box only; nothing knows about covering areas. | `text_field/layout.odin:560` (`session_caret`), `ime/appkit.odin` (`imp_first_rect`) |
| A child view over the middle of the root fails the frame check, unless a side view was opened. | `window/backdrop_darwin.odin:181` (`bd_hit_reaches_view`), called by `bd_verify` |
| The window reports lost focus when a child of the root is first responder, again unless a side view exists. | `window/classes.odin:457` (`focus_sync`), `imp_resign_first_responder` |
| `accessibility` publishes checkboxes, rows, buttons, groups and static text. It has no editable text role, value, selection or focus. | `accessibility/bridge_darwin.odin:15` (`Role`) |

What already works and is reused unchanged:

- `ime.Session`, `Route`, `install_routed`, the selector table and `view_to_screen`. They take any view.
- Shortcuts: `imp_equivalent` acts only if its view is first responder. The edit actions go to the first
  responder and then up the responder chain.
- `text_field.Slot`, undo, clipboard and selection. They belong to the field or the editor, not to a view.

### How clients would use it

Both products keep one view and hand it over themselves. The hand-over is duplicated, and differs:

| Client | Today |
| --- | --- |
| Strip workspace, `workspace_host/text_client.odin` (`service_text_client`) | Cancels, detaches, discards, attaches on a later service turn, with a branch per editor kind |
| `rich_editor/window.odin:266`, `:362` | Detach and discard in its own order |
| `document_host/native/client.odin` (`client_detach`) | A `pending` flag finished by `settled` |
| `canvas_window/tag_field_host.odin` | One field bound for the life of the window; document cards are read only for this reason (`docs/migration/card-bodies.md`, decision 2) |

All of them bind with `ime.attach(view, &session)` or `text_field.slot_init(&slot, view)`. A design in which
a pane *is* a view therefore needs no change in the editors except the view they are given.

### AppKit behaviour, measured

A throwaway program with an `NSWindow` that was never ordered front, activation prohibited, two sibling
`NSView` subclasses with `ime.install_routed` over a plain root:

- `makeFirstResponder:` works. `resignFirstResponder` returning false keeps the old responder and makes the
  call return false. `firstResponder` is already the new view inside `becomeFirstResponder`.
- Each child has its own non-nil `inputContext` whose `client` is that child.
- `mouseDown:`, `mouseUp:`, `mouseDragged:`, the right and other button messages, `scrollWheel:`,
  `magnifyWithEvent:`, `keyUp:` and `flagsChanged:` sent to a child arrive at the root by the responder chain.
  `acceptsFirstMouse:` does not; it answers false.
- Removing the focused child from its parent does not call its `resignFirstResponder`.
- `view_to_screen` gives the same result for a child that covers the root as for the root.
- Mouse events sent with `sendEvent:` to the unshown window had no effect, so click-to-focus is **not**
  covered by an offscreen test (section 9).

## 2. Decision

**One transparent child view per pane, with the same frame as the root.** It draws nothing. It is the
native identity of the editor: first responder, input context, session binding and accessible element.

- A late message for editor A arrives at A's view. It can never arrive at B. A gate on the view then
  refuses it, because A no longer has the keyboard.
- The frame equals the root's bounds, so an editor keeps its coordinates: top-left points of the root.
- Views are never reused for another editor.

Rejected: swapping sessions on one view (the present way: shared input context) and a per-editor
`NSTextInputContext` on one view (needs manual activation, which no offscreen test can observe).

The root must not be a text client itself. Unhandled keys and actions travel from a pane to the root, and a
session bound there would edit a second document. Hosts use `Key_Mode.Normal`; a small field beside the
panes becomes a pane too.

## 3. User journey

1. Two documents are open side by side. A click in the left one puts the caret there.
2. The reader types `nihon`. Kana are underlined and the candidate window is under them.
3. With kana still marked, they click the right document. By that pane's policy the kana are kept or
   dropped, once, in the left document. The right document has the caret and gets the next key.
4. Command+Z and Command+V act on the right document. A shortcut it does not take goes to the host.
5. They drag the right pane, scroll it, and another pane covers part of it. The candidate window stays at
   the visible part of the line.
6. They close a pane while a conversion is open, or from a key in that pane. Its text is resolved, then the
   client is told, once, that it may free the editor.

## 4. Invariants

- **I1** At most one pane has the keyboard. It is the first responder. A closing pane keeps
  that identity until its in-flight message returns and the group can move the responder.
- **I2** Only that pane may have marked text.
- **I3** Native edits reach only the pane whose view received them, and only while it has the keyboard, is
  not resolving and is not closing. Every other native edit changes no document.
- **I4** A composition ends exactly once before the keyboard moves: by the pane's policy. If the client
  refuses `Commit`, `Cancel` is tried. If text is still marked, the move is refused and nothing changes.
- **I5** `discardMarkedText` is sent to the pane that lost the composition, while it refuses edits.
- **I6** A move or close asked for inside a native message of the focused pane, or inside a transition,
  waits. The latest move wins; a close is never lost.
- **I7** A close always succeeds in the end. If the client can resolve neither way, the marked text goes
  with the editor.
- **I8** `closed` is called once, outside native messages of that pane, and is the last call for that client.
- **I9** A candidate rectangle lies inside a visible part of the pane; with no visible part, inside the root.
- **I10** With no gate on a view, every `ime` message behaves as before. With `text_subviews` off, `window`
  behaves as before.

Limit of I3: after A, B, A, a message that an input method kept from A's first turn reaches A while A may
edit. It cannot be told from new typing. I5 is what prevents it.

## 5. Packages and API

`text_panes` (package `gekko_text_panes`) imports `ime` and system bindings. It must not import `window`,
`ui`, `bridge`, `text_field`, `pasteboard` or `accessibility`. The host connects it to a window.

### `ime`: an optional gate on a view (`ime/gate.odin`)

```odin
// Set by the owner of a view that outlives the sessions bound to it. Every field is optional.
Gate :: struct {
	user:   rawptr,
	enter:  proc(user: rawptr), // before a native message pins the session
	permit: proc(user: rawptr, kind: Message_Kind) -> bool,
	clip:   proc(user: rawptr, r: Rect) -> (Rect, bool), // a candidate rectangle, in screen points
	leave:  proc(user: rawptr), // after the unpin and after Route.settled
}
install_gated :: proc(cls: NS.Class) -> Install_Error // install_routed plus the gate ivar
view_set_gate :: proc(view: rawptr, g: ^Gate) -> bool // false: not installed, or a session is bound
view_document :: proc(view: rawptr) -> (View, bool)   // the bound client's document; borrowed for the call
```

`Session` gains `gate: Gate`, copied by `attach` and cleared by `detach`. `install` and `install_routed` do
not change, so existing classes gain no ivar.

### `text_panes`

```odin
MAX_PANES :: 16
MAX_PARTS :: 64

Id :: distinct u64 // 0: no pane. Never reused within a group.
Resolve :: enum u8 {Unset, Commit, Cancel}
Error :: enum u8 {
	None, Not_Main_Thread, Not_Ready, Bad_Config, Root_Is_Client, Class, Full, Allocation, Unknown,
	No_Client,     // no session is bound to the pane's view
	No_Resolve,    // the session has a deliver or snapshot route but Client.resolve is nil
	Composing,     // the outgoing client could not end its composition
	Refused,       // AppKit kept another first responder
	Busy, Bad_Placement,
}

Client :: struct {
	user:    rawptr, // lifetime: the caller owns it until closed is called
	resolve: proc(user: rawptr, how: Resolve) -> bool, // nil: ime.unmark or ime.cancel on the session
	focus:   proc(user: rawptr, focused: bool),
	closed:  proc(user: rawptr), // required; detach the session here, then the editor may be freed
}
Pane_Config :: struct {
	name:    string,  // accessible name; copied
	resolve: Resolve, // required
	client:  Client,
}
Group_Config :: struct {
	user: rawptr,
	wake: proc(user: rawptr), // required: call service soon, from outside any callback
}

group_init    :: proc(g: ^Group, root: rawptr, c: Group_Config, allocator := context.allocator) -> Error
group_destroy :: proc(g: ^Group) -> Error // Busy while a pane is open or a native message runs
open    :: proc(g: ^Group, c: Pane_Config) -> (Id, Error)
view    :: proc(g: ^Group, id: Id) -> rawptr // for ime.attach or text_field.slot_init; borrowed until closed
place   :: proc(g: ^Group, id: Id, parts: []ime.Rect) -> Error // visible parts, root points; copied
focus   :: proc(g: ^Group, id: Id) -> (done: bool, err: Error) // 0 gives the keyboard to the root
focused :: proc(g: ^Group) -> Id
at      :: proc(g: ^Group, x, y: f64) -> Id // the open pane with a visible part here
changed :: proc(g: ^Group, id: Id) // text, selection or scroll offset changed
close   :: proc(g: ^Group, id: Id, how := Resolve.Unset) -> (done: bool, err: Error)
service :: proc(g: ^Group) // finishes what waited
```

- `place`: `parts` are what the user can see, with covering areas already removed, as for
  `surface.composite_region`. Empty means hidden: the pane keeps the keyboard until the host moves it. A
  negative, zero-sized or nonfinite part, or more than 64, is `.Bad_Placement` and keeps the old parts.
  Overlapping parts of two panes: the pane opened first owns the point.
- `place` with new parts, and `changed`, invalidate the coordinates of the pane if it is focused. `changed`
  also posts `AXValueChanged` and `AXSelectedTextChanged`.
- `done = false, err = .None` means the request waits (I6).
- For a `text_field.Field`, `resolve` calls `slot_blur(&slot, how)` and `closed` calls
  `slot_show(&slot, nil, .Cancel)`, then `slot_destroy`. The IME adapter combines the slot and group reports into one discard.

### Candidate clip (`text_panes/clip.odin`, no platform import)

`clip_rect :: proc(r: ime.Rect, parts: []ime.Rect) -> (ime.Rect, bool)`

1. If `r` overlaps parts with positive area, return the largest intersection. Ties: the lower index.
2. Otherwise choose the part with the smallest squared distance to `r`. Ties: the lower index. Shrink `r` to
   at most the part's size, with width at least `min(1, part.w)`, and move it the least distance inside.
3. No parts: false. The caller then uses the root's bounds as the only part.

### `window`

```odin
// Child views of the window's view may take the pointer and the keyboard. The window then counts as
// focused while one of them is first responder. Off by default; replaced content starts with it off.
allow_text_subviews :: proc(w: ^Window, on: bool) -> bool
```

Main thread, while Live or inside `init`; otherwise false. It adds `text_subviews: bool` to `Window`.

- `bd_hit_reaches_view`: also accept a descendant of the view when the flag is set.
- `focus_sync`: also use `side_native_has_focus` when the flag is set.
- `imp_resign_first_responder`: with the flag set, do not report a loss at once, because the next responder
  may be a child. `window_health_tick` calls `focus_sync` after its poll when the flag is set, so a real loss
  is reported at the next tick.

### Host wiring

```odin
// Config.key_mode = .Normal. In the init hook:
window.allow_text_subviews(w, true)
panes.group_init(&h.panes, rawptr(native.view), {user = h, wake = wake})
id, err := panes.open(&h.panes, {name = "Left", resolve = .Commit, client = {user = e, resolve = e_resolve, closed = e_closed}})
ime.attach(panes.view(&h.panes, id), &e.session)
```

Each layout pass calls `place`. The pointer hook keeps working: events reach the root as before, and the
host uses `at` to choose the editor. On Down it also calls `focus(at(x, y))`, which is a no-op if AppKit
already moved the keyboard. The host keeps the pane of the Down for Drag and Up. The close hook closes every
pane and then calls `group_destroy`.

A key the pane's client answers with `.Next_Responder` arrives at the window's `key` hook. A client must not
also call that hook itself.

## 6. How it works

**The pane class** `GekkoTextPane` is an `NSView` subclass, registered once: `ime.install_gated`, an ivar to
its slot, and the methods below. Every method first reads the ivar; nil gives the inert answer.

| Method | Behaviour |
| --- | --- |
| `hitTest:` | Self if the pane is open, has a session, and `at` gives this pane. Otherwise nil. |
| `acceptsFirstMouse:` | The parent's answer |
| `becomeFirstResponder` | False unless open with a session. Otherwise sets `focused`, then `Client.focus(true)`. |
| `resignFirstResponder` | The rule below |
| `isAccessibilityElement` | Open and at least one part |
| `accessibilityRole`, `accessibilityLabel` | `AXTextArea`, `name` |
| `accessibilityFrame` | Bounding box of the parts, on screen |
| `accessibilityValue`, `accessibilityNumberOfCharacters`, `accessibilitySelectedText`, `accessibilitySelectedTextRange` | From `ime.view_document`, in UTF-16 units |
| `isAccessibilityFocused`, `setAccessibilityFocused:` | `focused` equals this pane; true calls `focus` |

**Losing the keyboard** has one path, `resignFirstResponder`, whoever starts it (click, `focus`, `close`,
a side view, other host code):

1. If the pane is already resolving, or is not idle, return false. Idle means `depth == 0` and the bound
   session has no pin and is not busy.
2. Set `resolving`. If `view_document` has a mark, hold the discard and resolve with the policy; if the mark is still there and
   the policy was `Commit`, resolve with `Cancel`.
3. If the mark is still there and the pane is not closing, clear `resolving` and return false.
4. Report an ended mark with `ime.composition_ended` for the current session and release the discard hold. The IME adapter sends once for the outgoing context.
5. Clear `focused` and `resolving`, call `Client.focus(false)`, return true.

**Transitions.** `moving` is a counter on the group. It is raised for the whole of both responder methods,
the part of `focus` and `close` that acts, and a finishing pass. While it is above zero:

- `focus` and `close` only store their request and call `wake`; `close` still sets the phase `Closing` at once.
- `Gate.leave` and `service` run no waiting close and no pending move. If something waits they call `wake`.
- No view is swept, and `group_destroy` is `.Busy`.

`depth` alone is not enough. A message that `Gate.permit` refuses still pins and unpins (`message_begin` in
`ime/route.odin`, `query_session` in `ime/appkit.odin`), so `discardMarkedText` in step 4 can bring `depth`
from 0 to 1 and back to 0. Without `moving`, a close asked for in step 2 would run there, and step 5 would
call `Client.focus` after `closed`. `close` and `focus` hold the counter too, because `moving` in the
responder methods ends before `makeFirstResponder:` returns: a `service` from the root's own focus hook could
otherwise finish the same close twice. `resignFirstResponder` does not test `moving`, only step 1.

**`focus`**: check the target; if `moving` is above zero or the focused pane is not idle, store it as the only pending
move. Otherwise clear any pending move, call `makeFirstResponder:`, and compare the result: old pane still
marked gives `.Composing`, another mismatch `.Refused`. Focusing the current pane clears a pending move.

**`close`**: phase `Closing`; from here native edits and queries are refused. If `moving` is zero
and this pane is idle it runs now, otherwise it waits: move the keyboard to the root if this pane has it, make
the id unknown, call `closed`, detach a session that is still bound, then retire the view. If that detach is
`Busy`, keep the slot and both ivars in phase `Closed`, and `wake`; the next pass repeats only the detach.

**Retiring** clears both pointers the view holds into the slot, in this order: `ime.detach(view)`,
`ime.view_set_gate(view, nil)` (it refuses while a session is bound), then the pane's own slot ivar. The slot
keeps the view pointer until the sweep and is not reused before it.

**Retired views** stay in the parent, inert, while a mouse button is down, so the rest of a drag still
reaches the root. Every public call made while `moving` is zero sweeps them: `removeFromSuperview`,
release, free the name, clear the slot. A view that something else still retains then has no pointer into the group.

**Finishing**: `Gate.leave` lowers `depth`. At zero, and with `moving` zero, it runs one pass: the waiting
closes whose own pane is idle, in slot order, then the pending move if the focused pane is idle. `service` runs
the same pass once per call. Whatever still waits afterwards, or because `moving` is above zero, gets a `wake`.
A request made by a callback of a pass waits for the next one, so callbacks cannot loop.
The pass holds `moving` itself, so it calls the acting parts of `close` and `focus` directly, not the public ones.

## 7. Ownership and failure

| Thing | Owner and end |
| --- | --- |
| `Group` | Caller, at a stable address from `group_init` to a successful `group_destroy` |
| Root view | Borrowed; the caller destroys the group in the window's close hook |
| Pane view | Group, +1. Retiring clears its slot ivar and its gate ivar; the sweep then releases the view and clears the slot. |
| `Gate` | Stored in the pane's slot; the view's gate ivar (`ime`) points to it until the view is retired, and the session holds a value copy until `detach` |
| Editor and session | Client, until `closed` returns |
| `name` | Copied with the group's allocator, freed in the sweep |

- `open` fails with nothing left behind: name first, then view, then the slot is published.
- `group_init` finds the ivar `ime.IVAR_NAME` on the root's class: `.Root_Is_Client`.
- `place` and `focus` allocate nothing.
- `group_destroy` is `.Busy` while a pane is open, closing or not yet retired, `moving` is above zero, or a message runs. It
  ignores a held mouse button. If the root receives a removal callback during
  teardown, an attempt to open another pane returns `.Busy`.
- `Client` and `Group_Config` callbacks run with the context saved by `group_init`.

## 8. Quint model (`text_panes/panes.qnt`)

State arithmetic is one clip formula, checked by brute force in a test. No Lean.

Panes 1 to 3, tokens 1 to 6. State: `op`, `arg`, `commit`, `done`; `phase[p]` in `absent, open, closing`;
`focus` 0 to 3; `pinned` (a key event is open in the focused pane); `pending` -1 to 3; `mark[p]`; `doc[p]`;
`policy[p]`; `fresh`; `owners` (the editor for each used token); `dropped`; `gone` (tokens in closed editors); `retired` (panes with an old view);
`stuck` (the client resolves neither way); `calls[p]` (`closed` calls); and accepted close requests.

| Action | Effect |
| --- | --- |
| `open(p, c)` | From `absent`: empty document, new view, policy `c` |
| `focus(p)` | Section 6. Stuck with a mark: refused, unchanged. |
| `native(p)` | `makeFirstResponder:` by foreign code. A pinned pane refuses to resign. An already current responder remains current. |
| `close(p, c)` | At once, or waiting if `p` is focused and pinned |
| `keyBegin`, `keyEnd` | `keyEnd` runs waiting closes, then the pending move |
| `mark(p)`, `insert(p)` | Delivered to the view of any open pane. Without the keyboard, or closing: refused, the token is not used up. |
| `stale(p)` | An insertion delivered to a retired view: nothing changes |
| `setStuck(b)` | Changes the client |

`safe`: every used token is in exactly one of a document, a mark, `dropped` or `gone`; `mark[p] != 0`
implies `focus == p`; `focus != 0` implies that phase is not `absent`; `pinned` implies `focus != 0`; a
pending move or a `closing` phase implies `pinned`; each token stays in the pane that received it;
`calls[p]` plus any waiting close equals the number of accepted close requests.

Directed runs: `commitThenMoveTest`, `cancelThenMoveTest`, `lateInsertTest`, `moveInsideKeyTest`,
`latestMoveWinsTest`, `closeInsideKeyTest`, `closeWhileMarkedTest`, `stuckMoveTest`, `stuckCloseTest`,
`staleViewTest`, `foreignMoveTest`.

Each action is atomic. Requests from inside a transition (`moving`) are therefore not modelled; the native
tests `requests_while_resigning_wait` and `close_in_every_phase` cover them.

`text_panes/replay` drives the shipped group, real `ime` sessions and real Objective-C messages in an unshown
window, as `text_field/replay` does. It reads every column from the public API, the views and the sessions. It
keeps a retained pointer to each retired view for `stale`.

## 9. Acceptance tests

`tests/text_panes`: an unshown 300 by 120 window with activation prohibited and a fake input context per view that counts
discards, and scripted `interpretKeyEvents:`. The rig adds `inputContext` and `interpretKeyEvents:` to the pane
class at run time with `class_addMethod`. No test posts an event or uses the system pasteboard.

| Test | Expected |
| --- | --- |
| `only_the_focused_pane_edits` | A focused, `x` sent to A and to B: A `x`, B empty. After `focus(B)`: `y` to both gives A `x`, B `y`. |
| `focus_commits_then_moves` | A `ab` with `に` marked at 2, policy Commit: A `abに`, no mark; discard counts A 1, B 0; first responder is B |
| `focus_cancels_then_moves` | The same with Cancel: A `ab`, selection as before the mark |
| `late_text_reaches_no_editor` | After that move, `insertText:`, `setMarkedText:` and `unmarkText` to A's view: both documents, selections and revisions unchanged |
| `discard_cannot_edit` | A context whose `discardMarkedText` sends `insertText: に` back: A holds one `に` |
| `resolve_cannot_edit` | A resolve hook tries to insert `x` before ending the mark. A keeps `abに` and owns one discard. |
| `refused_commit_cancels`, `stuck_client_keeps_focus` | Validator refuses: A `ab`, B focused. Neither works: `.Composing`, A focused, mark intact, B untouched |
| `move_inside_a_key_waits` | `focus(B)` in A's key, then `insertText: z`: A gets `z`; B is focused after `keyDown:` returns. B then root in one key: root. |
| `foreign_move_obeys_the_rule` | `makeFirstResponder:` directly: idle moves and commits; inside a key it returns false |
| `close_inside_a_key_waits` | `closed` is 0 during the event, 1 after; text sent after `close` in the same key is refused |
| `close_in_every_phase` | Unfocused, focused, marked with either policy, stuck, closing twice, from `resolve`, from `focus(false)`, from another pane's `closed`, from `settled`: `closed` once each, root is first responder where the pane had the keyboard, no leak. A close asked for in a callback finishes in the test's next `service`. |
| `requests_while_resigning_wait` | A focused with a mark; its `resolve` calls `close(A)` and `service`; its context's `discardMarkedText` sends `insertText:` and `selectedRange` back. `focus(B)`: the call log of A is `resolve`, `focus(false)`, with `closed` still 0 and `wake` called. After `service`: `closed` once, and it is the last entry. The same with `focus(C)` instead of `close(A)`: no `makeFirstResponder:` inside `resignFirstResponder` (B gets `focus(true)` first), C focused after `service`. `service` from the root's `becomeFirstResponder` during `close(A)`: `closed` once. |
| `client_may_free_in_closed` | The editor is freed in `closed`; the old view then answers `selectedRange` with `NSNotFound`. Retained past the sweep and `group_destroy`, both its ivars are nil and `insertText:` changes nothing. |
| `retired_view_forwards_a_drag` | Button held (test seam), close, then `mouseUp:` to the old view reaches the root; after release the next call removes the view |
| `candidate_rect_follows_parts` | Parts (10,10,100,50) and (10,80,100,20). Caret (20,30,1,16): the same. (20,50,1,16): (20,50,1,10). (200,30,1,16): (109,30,1,16). (20,62,1,10): (20,50,1,10). No parts, (20,500,1,16): (20,104,1,16). All converted to the screen by hand from the window origin. |
| `clip_matches_brute_force` | Integer rectangles on a 6 by 6 grid with one and two parts: area by counting cells, least move by trying every position |
| `moving_a_pane_invalidates` | New parts, `changed`: one invalidation on the focused view. Equal parts, or an unfocused pane: none |
| `clicks_follow_visible_parts` | Root `hitTest:`: inside a part gives that pane; gap, covered area and closed pane give the root |
| `shortcuts_go_to_the_focused_pane` | Command+Z through `performKeyEquivalent:` on the root: only the focused pane's route runs. Unhandled `copy:` reaches the root and no other pane. |
| `two_fields_keep_their_own_undo` | Two `text_field.Field` panes: type `a` in one, `b` in the other, undo in the first removes only `a` |
| `accessible_text_area` | Role, label, `a😀b` with selection 1..3 in UTF-16 units, frame of two parts, focus through `setAccessibilityFocused:` |
| `refusals_change_nothing` | Every `Error`, each failing allocation of `open`, 17 panes, 65 parts, a root that is a client |
| `ime`: `gate_is_inert_when_absent`, `gate_order` | Without a gate the `Route` test's counts hold. With one: enter, permit, deliver, settled, leave; `settled` may destroy the session. |
| `window`: `text_subviews_keep_the_window_verified` | A child that takes hits over the centre: `bd_verify` false with the flag off, true with it on |
| `window`: `text_subviews_count_as_focus` | Child first responder: `focus_sync` inactive with the flag off, active with it on (key state injected); resign with it on reports nothing until the tick |

Mutation controls. Each baseline passes, and each mutant must fail the named test with its message:

| Control | Change | Test |
| --- | --- | --- |
| `open-gate` | `message_begin` ignores `Gate.permit` | `late_text_reaches_no_editor` |
| `kept-composition` | `resignFirstResponder` skips step 2 | `focus_commits_then_moves` |
| `open-while-resolving` | `permit` ignores `resolving` | `resolve_cannot_edit` |
| `close-now` | `close` ignores the idle test | `close_inside_a_key_waits` |
| `finish-while-moving` | `Gate.leave` ignores `moving` | `requests_while_resigning_wait` (the fixture detects the nested AppKit responder request; the independent resign guard can still refuse it) |
| `unclipped` | `imp_first_rect` ignores `Gate.clip` | `candidate_rect_follows_parts` |
| `covered-hit` | `hitTest:` answers self for every open pane | `clicks_follow_visible_parts` |
| `lost-subview` | `bd_hit_reaches_view` without the flag | `text_subviews_keep_the_window_verified` |
| `corrupt-trace` | One `focus` value in `commitThenMoveTest` | The replay names the step and column |

## 10. Verification task

```toml
[tasks."verify:text-panes"]
description = "Verify several text panes in one window: focus, marked text, close, candidate clipping, Quint replay and mutation controls"
depends = ["build:raven"]
run = "python -B tests/text_panes/check.py"
```

`verify:text-panes` is also added to `depends` of `[tasks.test]` and to `wait_for` of `verify:window-text`.
`verify:packages` gains:

```sh
production_deps text_panes --require ime --forbid window --forbid ui --forbid bridge --forbid scene_paint --forbid text_field --forbid pasteboard --forbid accessibility
```

`tests/text_panes/check.py` takes its modes from `scripts/check_modes.py` and uses `gate_verdicts` and
`shared_build`, with at most two builds at once. It keeps logs and a manifest in `.raven/text-panes-check.*`,
and a private temporary directory under the root of `scripts/odin_paths.py`. In order:

1. Tool versions. `text_panes/clip.odin` imports no system package.
2. `quint check`; the directed traces, whose names must equal section 8; replay; then 100 random traces of 60
   steps with seed 12345.
3. All tests of `tests/text_panes`, the `ime` tests, and the two named `window` tests, with
   `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, one thread, inline. Counts must match the sources.
4. The mutation controls on private copies. Sources unchanged at the end.

## 11. Files

| File | Change |
| --- | --- |
| `ime/gate.odin` | New: `Gate`, `install_gated`, `view_set_gate`, `view_document` |
| `ime/session.odin`, `ime/route.odin`, `ime/appkit.odin` | `Session.gate`; the calls listed in step 1 |
| `ime/gate_test.odin`, `ime/design.md` | New tests; a short "Gate" section |
| `text_panes/panes.odin`, `native.odin`, `clip.odin`, `panes.qnt`, `replay/main.odin` | New |
| `tests/text_panes/rig/rig.odin`, `panes_test.odin`, `clip_test.odin`, `class_collision/main.odin`, `check.py` | New |
| `window/text_subviews.odin`, `window/text_subviews_test.odin` | New |
| `window/types.odin`, `classes.odin`, `backdrop_darwin.odin`, `session.odin`, `replace.odin` | The flag and its four readers; cleared at the exchange |
| `mise.toml`, `ODIN-PACKAGES.md`, `README.md` | Task, package rule, a short usage section |

## 12. Implementation instructions

Run the type check after every edit. Names and comments mention no product.

1. **`ime` gate.** Add `gate: Gate` to `Session`. Add a helper `pin(s)` that calls `gate.enter`, then
   `s.pins += 1`. Use it where `pins` is raised in
   `message_begin`, `query_session`, `imp_equivalent` and the routed branch of `imp_key_down`. The unrouted
   branch there stays as it is: step 2 keeps gated sessions out of it. In `query_release` copy `s.gate` to a local first,
   keep the present code, turn its early return into a condition, and call the copy's `leave` last. Nothing
   may read `s` after `settled`.
2. `message_begin` and `query_permitted` ask `gate.permit` before `route.permit`. `imp_key_down` returns
   before pinning if the gate refuses `.Command`. `imp_equivalent` skips the client then. `routed` is also
   true for a gated session, so the unrouted branches never run with a gate.
3. `imp_first_rect` passes a successful rectangle through `gate.clip`; false returns the zero rectangle and
   leaves `actual` missing. `attach` copies the gate from the ivar if the class has one; `detach` clears it.
4. Write `ime/gate_test.odin`. Run the whole `ime` suite: existing tests must pass unedited.
5. **`window` flag** as in section 5. Clear it in `window_replace_step` beside `w.native_state.focus = {}`,
   before the new `init`. Write the two tests after the pattern of `window/backdrop_verify6_darwin_window_test.odin`.
6. **`clip.odin`** and `clip_test.odin`.
7. **`panes.odin`**: types and a `Group` with inline `[MAX_PANES]` slots, each with inline parts, serial, phase
   (`Free, Open, Closing, Closed, Retired`), `depth`, `resolving`, policy, client, gate and view. Fields:
   `focused`, `pending`, `moving` (a counter, section 6), `ctx`, `pressed: proc() -> bool` (default: `NSEvent.pressedMouseButtons`
   is not zero; tests replace it). `Id` is `serial * MAX_PANES + index`, with serials from 1.
8. **`native.odin`**: the class, its methods, the gate callbacks. Each `proc "c"` sets the context, and has an
   autorelease pool unless it returns an object. Write a `// lifetime:` comment for the ivar, the gate user and
   each borrowed pointer. Set the ivar and the gate before `addSubview:`, with width and height autoresizing.
9. Copy a client's callback and user to locals before calling, and find the slot again by id afterwards: the
   callback can ask to close panes. Lower `moving` on every return path. Both finishing callers share one
   procedure that tests `moving` first.
10. **Tests**, then the model and replay, then `check.py` and the mise lines. Prove each control once:
    baseline passes, mutant fails with the named message.
11. Run `verify:packages`, `verify:safety`, `verify:text-panes`, `verify:text-field` and `test:ime`. Report
    `test:window` as run or not run. Replace the status line at the top of this file with what was measured.

## 13. Verification result

`mise run --jobs 2 verify:text-panes` passed on macOS with Odin dev-2026-12
and unoptimized builds. It ran 29 text-pane tests and an isolated class
registration refusal, 37 IME tests, and two window subview tests. Quint
checked 11 directed traces and 100 seeded traces of 60 steps with seed
12345. The native replay compared 65 directed and 6,000 seeded transitions.
All eight source mutations and the corrupted focus trace were detected.

The offscreen fixture covers responder changes, input routing, stale
callbacks, candidate rectangle math and accessibility queries. The tests
also cover both fallible open allocations, retirement after a busy detach,
and calls from the wrong thread. AddressSanitizer and ThreadSanitizer each
passed the pane suite.

## 14. Left open

The existing editor hosts still own their binding and layout. Their duplicated
detach, discard and reattach sequences are listed in section 1. Switching to
pane views needs host wiring and visible rectangles for each editing area.

- **By hand, not tested offscreen**: a real click moving the keyboard, Kotoeri and other input methods, the
  position of the candidate window, dictation, the emoji panel and VoiceOver.
- Text drag and drop between panes or applications. Gekko has no dragging support; "drag" here is selection.
- Setting text or selection through accessibility, and an accessible name that changes.
- Tab order between panes. The host decides in its `command` hook and calls `focus`.
- Look Up at a point in a covered part: `characterIndexForPoint:` is not clipped.
- Up to one health tick of delay before the window reports that a foreign native control took the keyboard.
- Moving existing editors to panes. Each host with a text client on its root must first move that client into a
  pane and use `Key_Mode.Normal`.
- `text_field.Slot` keeps swapping fields on one view, with the limit in section 1. Hosts that need I3 between
  fields give each field its own pane.
