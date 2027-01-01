# Text field and shared text input routing

Status: implemented in Gekko for slice `gekko-text-field`, base `5a7fe71`. No consumer has moved.
Measured on 2026-12-24 (this Mac): `verify:text-field` passes (31 `ime` and 31 `text_field` tests
for `-o:none` and `-o:speed`, 16 Lean theorems, 4 directed and 100 random traces replayed natively,
7 mutation controls, the consumer in both modes). `test:ime`, `test:ime-multiline`, `test:text`,
`verify:packages`, `test:window`, `test:pasteboard` and `verify:resident-window` pass. The whole
`mise run test` was not run. Kotoeri, dictation and the emoji panel were not tried by hand.
Consumers were read at Emaki `56306a37` and Bukko `b299628c`; this slice does not change them.
"Must" marks a requirement. Paths without a prefix are in Gekko.

## Current gap

`ime` implements `NSTextInputClient` for one document: strict UTF-16 ranges, marked text, rollback
and an accept hook (`ime/session.odin:120`, `ime/appkit.odin:49`). It stops there on purpose:
"The host owns focus, layout, undo, key bindings" (`ime/design.md:3`). Every host has therefore
rebuilt the same layer, and the copies differ.

| Missing in Gekko | Evidence |
| --- | --- |
| A place to intercept messages. Hosts replace method implementations after `ime.install`. | Bukko `reader_window/find_native.odin:42`; Emaki `composer/native/adapter.odin:51`, `mac/native.odin:358`, `terminal/app/native.odin:323`, `workspace_host/text_selectors.odin:38`, `rich_editor/window.odin:1480` |
| A second full client exists because of this | Emaki `document_host/native/client.odin:116` |
| Selector names to editing commands | Six tables: Bukko `find_selectors.odin:13`, `popover_editor.odin:112`, `library_window/host.odin:652`; Emaki `mac/commands.odin:51`, `rich_editor/native.odin:511`, `document_host/native/client.odin:462` |
| Running a command after the session guard drops (`command` holds `busy`, `ime/session.odin:645`) | Three queues: `find_selectors.odin:36`, `popover_editor.odin:145`, `library_window/host.odin:711` |
| Grapheme movement across lines | `text.caret_boundaries` rejects hard breaks (`text/boundaries.odin:17`); popover splits paragraphs itself (`popover_editor.odin:164`) |
| Word movement | None of the three Bukko fields has it |
| Undo for small fields | None of the three Bukko fields has it |
| View to screen conversion | `find_geometry.odin:30`, `popover_view.odin:193`, `library_window/host.odin:721`, `rich_editor/window.odin:1066`, `composer/native/adapter.odin:380` |
| Telling the input method that its text was resolved | Only Emaki `mac/vim_native.odin:120` calls `discardMarkedText`, and only with Vim on |
| Swapping sessions on one view | `popover_editor.odin:59` and `:85` detach and attach by hand |

### Consumer defects found while reading

These are evidence for the shared design. They are not fixed here.

- Bukko find and popover drop a queued command if text arrives later in the same key event, because
  its revision no longer matches (`find_selectors.odin:60`, `popover_editor.odin:191`).
- The library field queues at most 8 edits, ignores the ninth, and applies them on the next service
  tick, so after any later text (`library_window/host.odin:711` and `:1295`).
- Shift+Left then Shift+Right in the library field cannot shrink a selection: it moves `lo` and `hi`
  separately and keeps no anchor (`library_window/host.odin:872`).
- Find and popover report the whole requested range from `firstRectForCharacterRange` even when only
  part of it is on the returned row (`find_geometry.odin:31`, `popover_view.odin:194`).
- `document_host` matches `selectLeft:` and similar names. AppKit sends
  `moveLeftAndModifySelection:`, which that switch ignores (`client.odin:470`).
- After a swap or blur the input method can still hold the old composition, except in the one Emaki
  path above. A late `insertText:` would then add the text again or to another field.

## What each implementation guarantees

All coordinates are view points with a top-left origin; all storage is UTF-8 with byte offsets.

| | Find (Bukko) | Popover note (Bukko) | Library and modal (Bukko) | Composer and Stream (Emaki) | Mac, Code, Rich, Terminal (Emaki) |
| --- | --- | --- | --- | --- | --- |
| Storage | `ime.Session` plus display copy | `ime.Session` plus draft | `ime.Session` plus controller copy | Own engine; the session only marks the view | Own engine, mirrored into a session |
| Limit | 256 bytes | 8192 bytes; an oversized note may shrink | 4096 bytes (`lib.MAX_ID`) | Engine | Engine |
| Hard breaks | Each becomes one space | Kept | Rejected | Kept | Kept; Rich shows one line to AppKit |
| NUL | Rejected | Rejected | Rejected | Not checked | Not checked |
| Over limit | Restores committed text, "Invalid input" | Refused whole, notice | Restores committed text | n/a | n/a |
| Selection | Anchor and caret | Anchor and caret | Low and high only | Anchor and head | Anchor and head |
| Up, Down | Ignored | Visual rows | Move the result list | Engine | Engine |
| Return | Next match; Shift reverses; repeat ignored | Newline | Activates a result | Newline; Command submits | Engine |
| Paste while marked | Cancels, then pastes | Refused | No paste | Engine | Mac keeps the mark, then pastes |
| Undo | No | No | No | Engine | Engine |
| Blur | Cancels | Cancels | Cancels | Cancels | Mac keeps; Terminal, and Code and Rich in the workspace, cancel. Standalone Rich was not checked. |
| Range conversion | Strict (session) | Strict (session) | Strict (session) | Strict, scans the text | Strict; `code_input/ime.odin` clamps |
| Allocation failure | Restores | Refused | Host failure | Reported | Reported or fatal |
| Colour | Host paints | Host paints | Host paints | Host paints | Host paints |
| Native tests | `find_native_test.odin` | `popover_native_test.odin` | `window_test.odin` | `adapter_test.odin`, `embedded_test.odin` | `ime_test.odin`, `window_test.odin`, `code_ime_test.odin` |

### Decisions where they disagree

| Topic | Decision |
| --- | --- |
| Hard breaks in a single line | Option `line_breaks`: `Reject` or `Space`. `Space` replaces each break scalar with one space. Every break is one UTF-16 unit, so native ranges stay valid. CRLF becomes two spaces, as find does today. |
| NUL | Rejected unless `allow_nul`. |
| Limit | Bytes, required. New text is accepted if it is within the limit or no longer than the old text. A refusal changes nothing; text is never cut. |
| Refused commit during composition | The composition is cancelled and the input method is told. Keeping it would leave marked text that no input method owns. |
| Refused mark | The previous mark stays. The input method still owns it and will send another update. |
| Selection | Anchor and caret. |
| Any command except Escape while marked | Consumed with no effect and not shown to the host, as in find and popover. |
| Up, Down, Return, Tab, Escape | The host's `command` hook sees every other command first. Defaults: a multi-line field moves by row and inserts a newline. A single-line field leaves all of these unhandled. Tab is never inserted. |
| Return, Tab or Escape in the key event that ended a composition | Consumed, as in find and popover. |
| Key repeat, Shift+Return | Host policy, using the `Key_State` passed to `command`. |
| Command order | Applied when received, before the next message. No queue. |
| Copy, cut, paste, undo, redo, select all while marked | Refused with `Composing`, as in popover. A host that wants find's behaviour calls `resolve` from its `equivalent` hook first. |
| Blur, swap, press while marked | `Commit` or `Cancel`. There is no default: an unset policy is `Bad_Config`. |
| Up and Down column | The starting x is kept across consecutive vertical moves. |
| Returned candidate range | Ends at the first row, as Rich does. |
| Escape while composing | Restores the text and selection from before the composition (current `ime`). |
| Colour, glyph caching, chrome | Stay in the host. The field returns geometry only. |

## User journey

1. A reader clicks the search field. The host calls `slot_show`, and the caret appears.
2. They type `nihon`. Kana appear underlined and the candidate window sits under them, also when the
   field has scrolled. They choose 日本. Command+Z removes it in one step.
3. Option+Left and Option+Delete work by word. Delete after 👨‍👩‍👧 removes the whole emoji.
4. With kana still marked they open the note editor in the same view. The kana are kept or dropped by
   the host's policy, once, and never appear in the note.
5. They paste a text that is too long. Nothing changes and the host shows its own notice.

## Invariants

1. A view has at most one active field, and a field is active in at most one slot.
2. Each accepted native insertion is in exactly one document exactly once. A composition ends exactly
   once: committed, or cancelled by policy, Escape or refusal.
3. A field that is not active has no marked text.
4. A swap or blur requested inside a native message takes effect when the outermost message or key
   event returns. Until then messages go to the old field. The latest swap wins. A blur never
   replaces a pending swap.
5. After the host ends a composition, `discardMarkedText` is sent once, while the client refuses edits.
6. A refused edit leaves bytes, selection, mark, history and revision unchanged, except the refused
   commit rule above.
7. The caret, anchor and every movement result are caret stops: never inside a grapheme or CRLF.
   Ranges from AppKit need only be scalar boundaries, as `ime` already requires.
8. Undo restores exact bytes and the directed selection. One composition is one undo step.
9. Painted rows, hits and candidate rectangles come from the same layout procedure and spec.
10. Host callbacks run when the session is not busy, so they may read or edit the field.

## Packages

`ime` keeps the native protocol and gains the parts large editors share. A new package `text_field`
owns small fields. It imports `ime`, `text` and `pasteboard`, never `window`, `ui`, `bridge`,
`scene_paint` or `surface`. Adding the field to `ime` would force pasteboard and history on editors
that have their own.

All additions to `ime` are inert until used. With an empty `Route` every existing message must behave
as it does now, and `install` must add the same methods as now.

### `ime/selectors.odin` (no platform import)

```odin
Edit_Op :: enum u8 {
	None,
	Left, Right, Word_Left, Word_Right, Up, Down,
	Line_Start, Line_End, Paragraph_Start, Paragraph_End, Document_Start, Document_End,
	Delete_Backward, Delete_Forward, Delete_Word_Backward, Delete_Word_Forward,
	Delete_To_Line_Start, Delete_To_Line_End, Delete_To_Paragraph_Start, Delete_To_Paragraph_End,
	Newline, Tab, Backtab, Cancel,
	Select_All, Copy, Cut, Paste, Undo, Redo,
}
Edit_Command :: struct {op: Edit_Op, extend: bool}

edit_command :: proc(selector: string) -> (Edit_Command, bool)
// chars is the character of command_key. Command must be held; Option or Control gives false.
edit_shortcut :: proc(chars: string, shift, option, control: bool) -> (Edit_Command, bool)
```

Names are exact and case-sensitive. Rows marked * also accept the `AndModifySelection:` form
(`moveLeft:` and `moveLeftAndModifySelection:`), which sets `extend`.

| Op | Selectors |
| --- | --- |
| Left*, Right* | `moveLeft:` `moveBackward:` / `moveRight:` `moveForward:` |
| Word_Left*, Word_Right* | `moveWordLeft:` `moveWordBackward:` / `moveWordRight:` `moveWordForward:` |
| Up*, Down* | `moveUp:` / `moveDown:` |
| Line_Start*, Line_End* | `moveToBeginningOfLine:` `moveToLeftEndOfLine:` / `moveToEndOfLine:` `moveToRightEndOfLine:` |
| Paragraph_Start*, Paragraph_End* | `moveToBeginningOfParagraph:` / `moveToEndOfParagraph:` |
| same, always extending | `moveParagraphBackwardAndModifySelection:` / `moveParagraphForwardAndModifySelection:` |
| Document_Start*, Document_End* | `moveToBeginningOfDocument:` / `moveToEndOfDocument:` |
| Delete_Backward, Delete_Forward | `deleteBackward:` `deleteBackwardByDecomposingPreviousCharacter:` / `deleteForward:` |
| Delete_Word_* | `deleteWordBackward:` / `deleteWordForward:` |
| Delete_To_Line_* | `deleteToBeginningOfLine:` / `deleteToEndOfLine:` |
| Delete_To_Paragraph_* | `deleteToBeginningOfParagraph:` / `deleteToEndOfParagraph:` |
| Newline | `insertNewline:` `insertLineBreak:` `insertNewlineIgnoringFieldEditor:` |
| Tab, Backtab, Cancel | `insertTab:` `insertTabIgnoringFieldEditor:` / `insertBacktab:` / `cancelOperation:` |
| Others | `selectAll:` `copy:` `cut:` `paste:` `undo:` `redo:` |

Shortcuts, after ASCII lower-casing: `c` `x` `v` `a` without Shift, `z` for undo, Shift+`z` for redo.
Command+arrows already arrive as selectors.

### `ime/ranges.odin` (no platform import, no allocation)

```odin
// Strict: in bounds, no wrap, both ends on scalar starts. A missing range gives false.
range_to_bytes :: proc(value: string, r: Range) -> (lo, hi: int, ok: bool)
bytes_to_range :: proc(value: string, lo, hi: int) -> (r: Range, ok: bool)
```

`value` must be valid UTF-8. Each call scans it once. This replaces the hand-written strict checks in
Composer; sessions keep using their index tables.

### `ime/geometry.odin` (`#+build darwin`)

```odin
view_to_screen :: proc(view: rawptr, r: Rect) -> (Rect, bool)        // from top-left view points
screen_to_view :: proc(view: rawptr, p: Point) -> (Point, bool)
invalidate_coordinates :: proc(view: rawptr)                         // no input context: no-op
discard_marked_text :: proc(view: rawptr)
```

Both conversions subtract the bounds origin and fail for a nil view, a view without a window, or a
nonfinite result. `y_local = bounds.y + bounds.h - (y + h)`, then `convertRect:toView:nil` and
`convertRectToScreen:`.

### `ime/route.odin` and `ime/appkit.odin`

```odin
Message_Kind :: enum u8 {Insert, Mark, Unmark, Cancel, Command, Query}
Key_State :: struct {
	present: bool, // inside a keyDown: or key equivalent
	key_code: u16,
	flags: u64,
	is_repeat, marked_at_entry: bool,
}
Message :: struct { // borrowed for the call
	kind: Message_Kind,
	text: string, // Insert, Mark
	selected, replacement: Range,
	selector: rawptr, // Command, Cancel
	key: Key_State,
}
Delivery :: enum u8 {Session, Handled, Refused}
Key_Route :: enum u8 {Interpret, Consumed, Next_Responder}

Route :: struct { // every field is optional; user is Session.user
	permit: proc(user: rawptr, kind: Message_Kind) -> bool,
	deliver: proc(user: rawptr, m: Message) -> Delivery,
	key: proc(user: rawptr, event: rawptr, k: Key_State) -> Key_Route,
	equivalent: proc(user: rawptr, event: rawptr, k: Key_State) -> bool,
	action: proc(user: rawptr, op: Edit_Op) -> bool,
	snapshot: proc(user: rawptr) -> (View, bool), // the document, when the session does not hold it
	settled: proc(user: rawptr),
}
session_set_route :: proc(s: ^Session, route: Route) -> Error // Not_Ready, Bound or Busy; only while unbound
current_key :: proc(s: ^Session) -> Key_State
install_routed :: proc(cls: NS.Class) -> Install_Error
```

Rules for the native entry points:

1. An edit message that arrives while `busy > 0`, or while another `deliver` is running, records
   `Busy` as today.
2. `permit` runs before any string conversion. `false` drops an edit with `last = Rejected`. For
   `Query` it gives the documented missing values.
3. After conversion `deliver` runs with `busy == 0` and the session pinned. `Session` continues with
   the current code. `Handled` stops. `Refused` stops and records `Rejected`, unless `deliver` set
   `last` itself.
4. `snapshot` replaces the session document for `selectedRange`, `markedRange`, `hasMarkedText`,
   substring, first rect and hit, using `range_to_bytes`. The `caret` and `hit` hooks receive that
   view.
5. `keyDown:` stores `Key_State`, then calls `key`. `Interpret` interprets once.
   `Next_Responder` forwards the event once.
6. `settled` runs once, after the outermost edit message, `keyDown:`, equivalent or action, when both
   `pins` and `busy` are zero. It may detach or destroy the session. The entry point must copy the
   procedure and `user` before unpinning and must not touch the session afterwards.
   Queries never cause `settled`.
7. `install_routed` calls `install`, then adds `performKeyEquivalent:`, `copy:`, `cut:`, `paste:`,
   `selectAll:`, `undo:` and `redo:`. The equivalent is offered only while the view is its window's
   first responder. If unhandled it calls the superclass implementation, found by walking up from the
   object's class to the class that owns our method. An unhandled action goes to
   `[nextResponder tryToPerform:with:]`.
   `ime` does not call `permit` before `equivalent`: a host must be able to handle its own shortcuts
   while edits are refused. An `equivalent` that edits must check its own permit. The actions do
   pass through `permit`.

### `text_field`

```odin
package gekko_text_field

MAX_SINGLE_BYTES :: 4096
MAX_MULTI_BYTES :: 16384

Resolve :: enum u8 {Unset, Commit, Cancel}
Line_Breaks :: enum u8 {Reject, Space}

Error :: enum u8 {
	None, Bad_Config, Invalid_Text, Too_Long, Invalid_Range, Composing,
	Busy, Not_Ready, Wrong_View, View_In_Use, Allocation, Layout,
}
Refusal :: enum u8 {
	Too_Long, Line_Break, Nul, Invalid_Text, Invalid_Range, Rejected,
	Composing, Allocation, Clipboard_Read, Clipboard_Write,
}

Clipboard :: struct {
	user: rawptr,
	read: proc(user: rawptr, allocator: runtime.Allocator) -> (data: []u8, present, ok: bool),
	write: proc(user: rawptr, value: string) -> bool,
}
system_clipboard :: proc() -> Clipboard

Config :: struct {
	multiline: bool,
	limit: int, // bytes, 1 ..= the MAX for the mode
	line_breaks: Line_Breaks, // single-line only
	allow_nul: bool,
	undo_bytes: int, // 0 disables undo, otherwise at least 2 * limit
	resolve: Resolve, // required; used by presses and as the slot default
	clipboard: Clipboard, // a nil procedure refuses the operation
}
Change :: struct {
	kind: enum u8 {Mark, Commit, Cancel, Undo, Redo, Selection},
	text_changed, committed_changed: bool,
	revision: u64,
}
Hooks :: struct { // every field is optional
	user: rawptr,
	permit: proc(user: rawptr) -> bool, // may native input edit now? Also gates the shortcuts and actions
	command: proc(user: rawptr, c: ime.Edit_Command, k: ime.Key_State) -> bool, // true consumes
	key: proc(user: rawptr, event: rawptr, k: ime.Key_State) -> ime.Key_Route,
	equivalent: proc(user: rawptr, event: rawptr, k: ime.Key_State) -> bool, // before the shortcuts
	validate: proc(user: rawptr, text: string) -> bool, // read only; field edits return Busy here
	changed: proc(user: rawptr, c: Change),
	refused: proc(user: rawptr, r: Refusal),
	settled: proc(user: rawptr), // outermost native message ended, swap applied
}

Field :: struct { /* private fields; keep at a stable address */ }

init :: proc(f: ^Field, config: Config, hooks: Hooks, value: string, allocator := context.allocator) -> Error
destroy :: proc(f: ^Field) -> Error // Busy while active, pending in a slot or in use

text :: proc(f: ^Field) -> string      // visible, including marked text; borrowed until the next edit
committed :: proc(f: ^Field) -> string // without the composition
selection :: proc(f: ^Field) -> (anchor, caret: int)
marked :: proc(f: ^Field) -> (lo, hi: int, ok: bool)
revision :: proc(f: ^Field) -> u64

set_text :: proc(f: ^Field, value: string, anchor, caret: int) -> Error // clears undo; Composing if marked
select :: proc(f: ^Field, anchor, caret: int) -> Error
insert :: proc(f: ^Field, value: string) -> Error // one undo step
perform :: proc(f: ^Field, c: ime.Edit_Command) -> bool // default behaviour, without the command hook
resolve :: proc(f: ^Field, how: Resolve) -> Error

Layout_Spec :: struct {
	box: ime.Rect, // top-left view points
	family: string,
	size, line_height: f64,
}
Row :: struct {lo, hi: int, x, top, width: f64} // bytes without the break; view points after scrolling

layout :: proc(f: ^Field, spec: Layout_Spec) -> Error
rows :: proc(f: ^Field) -> []Row // borrowed until the next edit, layout or scroll
caret_rect :: proc(f: ^Field) -> (ime.Rect, bool)
span_rects :: proc(f: ^Field, lo, hi: int, out: []ime.Rect) -> int
hit :: proc(f: ^Field, x, y: f64) -> (int, bool)
scroll :: proc(f: ^Field, dx, dy: f64) -> bool
press :: proc(f: ^Field, x, y: f64, extend: bool) -> bool
drag :: proc(f: ^Field, x, y: f64) -> bool
release :: proc(f: ^Field)

Slot :: struct { /* private fields; keep at a stable address */ }

install_class :: proc(cls: NS.Class) -> bool // fits window.Config.installer
slot_init :: proc(s: ^Slot, view: rawptr) -> Error
slot_show :: proc(s: ^Slot, f: ^Field, how: Resolve = .Unset) -> (done: bool, err: Error) // nil frees the view
slot_blur :: proc(s: ^Slot, how: Resolve = .Unset) -> (done: bool, err: Error)
slot_active :: proc(s: ^Slot) -> ^Field
slot_destroy :: proc(s: ^Slot) -> Error // Busy while a field is active or pending
```

`MAX_*` come from measurement. One Core Text line of ASCII text took 76 ms at 4096 bytes, 359 ms at
8192 and 1676 ms at 16384 (`-o:speed`, this Mac). A multi-line layout therefore never shapes a whole
paragraph.

## Behaviour

### Editing

- All edits go through `ime` session procedures. The session's `accept` hook does everything that can
  fail: NUL, limit, `validate`, and staging the undo entry. The session's `changed` hook only
  publishes staged data. `Hooks.changed` and `Hooks.refused` are called after the `ime` call returns.
- An `Undo` or `Redo` skips the limit and `validate`: that text was accepted before.
- Moving without `extend`: with a selection, `Left` goes to its start and `Right` to its end.
  Otherwise one caret stop. With `extend` only the caret moves.
- Deleting with a selection deletes it, whatever the op.
- Caret stops: split at hard breaks, treat CRLF as one break, and use `text.caret_boundaries` for the
  paragraph.
- `select` and `set_text` take caret stops only and return `Invalid_Range` inside a grapheme or CRLF.
  While composing the input method keeps its own scalar ranges. When an idle edit joins clusters
  around the new selection, the selection moves outward to stops (a collapsed caret moves forward)
  before it is published or stored for redo.
- Word stops: `-[NSAttributedString nextWordFromIndex:forward:]`, then move to the next caret stop in
  the same direction if the result is inside a grapheme.
- `Line_*` uses the visual row, or the paragraph if there is no layout. `Delete_To_Paragraph_End` at
  the end of a paragraph deletes the break.
- `Up` on the first row goes to the document start and `Down` on the last row to the end.
- Copy or cut with no selection is handled and does nothing. Cut deletes only after the write
  succeeded. Paste is one undo step. An absent clipboard text does nothing.

### Undo

An entry holds the position, removed bytes, inserted bytes and the directed selections before and
after. It comes from the common prefix and suffix, on scalar boundaries, of the committed text before
the edit (the rollback text during a composition) and the new committed text. Equal texts make no
entry.

Typing joins the previous entry if both are plain insertions, the new one starts where the last
ended, nothing sealed the entry, and it does not start a new word (previous text ends in whitespace
and new text does not). Any selection change, composition, deletion, paste, undo, blur or swap seals
it. Oldest entries are dropped until the total fits `undo_bytes`. A new edit drops redo entries.

### Layout

- Single line: one row. The field keeps a horizontal offset and moves it only as far as needed to
  keep the caret in the box, leaving 2 points at the right edge.
- Multi-line: greedy wrap at the last stop after a space or U+3000 that fits, otherwise at the last
  stop that fits, always at least one stop per row. Shape 128 bytes from the row start, cut at a
  caret stop; double the piece only if all of it fits and text remains. Then shape the row itself for
  its stops. The vertical offset follows the caret after an edit, until `scroll` is called.
- At a soft wrap a caret belongs to the start of the next row.
- Geometry uses primary caret positions.
- `layout` copies `family` and stores the spec. When AppKit asks for a rectangle after an edit but
  before the next paint, the field rebuilds rows from the stored spec first. Without a spec it
  reports a missing rectangle.
- A candidate rectangle is clamped into the box and is at least one point wide.
- If the box, family, size, line height or caret rectangle changes, an active field calls `invalidate_coordinates`.

### Blur, swap and ownership

`slot_show` checks the incoming field before changing anything: initialized, not in use by another
slot, not busy. While the active field's `validate` runs, `slot_show` and `slot_blur` return
`Busy` and leave any queued request as it was. Then, if the active session is pinned, it records the request and returns
`(false, None)`. Otherwise, or from `settled` later:

1. Resolve the active composition. If `validate` refuses a commit, cancel instead.
2. `ime.detach`. Then `discard_marked_text` if there was a composition. The view is unbound, so a
   late message from the input method does nothing.
3. `ime.attach` the incoming session. If that fails, attach the old one again and return the error.
4. `invalidate_coordinates`, then the outgoing field's `changed` hook, then `settled`.

`slot_blur`, `resolve`, Escape and `press` keep the field attached. They set a flag that makes
`permit` refuse edits while `discard_marked_text` runs.

The built-in Command shortcuts obey the same gate as the edit actions: `Hooks.equivalent` runs
first, then a recognized shortcut asks `permit` once. If that flag or `Hooks.permit` refuses,
nothing changes, no `refused` notice is sent, `last` is `Rejected` and the event goes to the
superclass. This includes copy and select all, as it does for `copy:` and `selectAll:`.

Showing the active field again clears a pending request. A view bound to a session that is not a
field's returns `View_In_Use` and stays as it is, so hosts can migrate one session at a time.

| Failure | Result |
| --- | --- |
| Allocation failure in any edit | `Refusal.Allocation`; state unchanged |
| Allocation or shaping failure in `layout` | `Layout` or `Allocation`; the old rows stay |
| Bad native string or range | `Invalid_Text` or `Invalid_Range`; state unchanged |
| `destroy` or `slot_destroy` during a message | `Busy`; retry from `settled` |
| View closes | `slot_show(nil)`, `slot_destroy`, `destroy`, before the view is released |

Owned bytes: session, undo entries, rows, stops, family. All use the allocator given to `init`, so a
host can still bound a field with its own heap, as find does.

## Files

| File | Change |
| --- | --- |
| `ime/selectors.odin`, `ime/ranges.odin`, `ime/geometry.odin`, `ime/route.odin` | New |
| `ime/session.odin` | Add `route`, `key` and `delivering` to `Session` |
| `ime/appkit.odin` | Route the entry points, add `install_routed` |
| `ime/route_test.odin` | New. Selector table, ranges, route rules |
| `ime/design.md` | Short section on routing |
| `text_field/field.odin` | Field, config, edits, commands |
| `text_field/history.odin` | Undo entries; no platform import |
| `text_field/motion.odin` | Stops, words, paragraphs |
| `text_field/layout.odin` | Rows, geometry, pointer |
| `text_field/slot.odin` | View ownership |
| `text_field/slot.qnt`, `text_field/replay/main.odin` | Model and native replay |
| `text_field/History.lean` | Undo arithmetic |
| `text_field/consumer/main.odin` | External consumer in an unattended window |
| `text_field/check.py` | The gate |
| `tests/text_field/*_test.odin` | Public API and protocol tests |
| `mise.toml`, `ODIN-PACKAGES.md` | Task, package checks, package note |

## Models and proofs

**Quint** (`text_field/slot.qnt`, Appendix A): two fields, one view, distinct delivery tokens, a held
composition, a pinned key event and pending requests. `safe` states invariants 1 to 4 and that the
input method holds exactly the current mark. The draft type-checks, its 4 directed runs pass, and
2000 random runs of 25 steps keep `safe`. Keeping `holds` after a resolution violates `safe`.

The replay drives the real protocol. It registers a view class whose `inputContext` returns a fake
object: `discardMarkedText` clears the harness's held token, and the harness computes `holds` from
that alone. `interpretKeyEvents:` is overridden to run the following rows until `keyEnd`, so a key
event really is open. The runner therefore reads the trace with `q.read_trace` and has its own loop
instead of `q.replay`. Token `t` is typed as the `t`-th of six distinct characters: `a`, `😀`, `に`,
`日`, `é`, `z`. Compare every column on every row, including `init`; compute them from the public
API, never from the expected row. Check for leaks.

**Lean** (`text_field/History.lean`, Appendix B): undo inverts an edit, joining two typed entries
equals applying both, the limit rule never grows an oversized text, eviction fits the budget and
keeps the newest entries, and any single edit fits `2 * limit`. The draft compiles. UTF-16 range
arithmetic is already proved in `ime/Range.lean`. Neither covers AppKit, allocation or Odin itself.

The appendices are the first drafts. The current files add: in `slot.qnt`, a validator veto of commits (the deferred
or immediate unmark is refused once as `Rejected` and the composition cancelled), the returned `done` flag and the
refusal count, and two directed runs of the deferred commit, accepted and vetoed (six directed runs in all). In
`History.lean`, the `diff_span` scans and retreats with in-bounds scalar endpoints, exact splice and inverse, and
byte vectors that `undo_spans_match_the_model` compares with the staged Odin entries.

## Acceptance tests

Tests in `tests/text_field` are an external package. They send real Objective-C messages to an
unshown view, with a fake input context and an in-memory clipboard. The window for rectangles is
created and never ordered. No test may read or write the system pasteboard.

| Test | Input | Expected, and why |
| --- | --- | --- |
| `japanese_conversion_is_one_step` | Mark `に`, mark `にほん`, insert `日本` | Text `日本`, caret byte 6, `selectedRange` {2,0} (3 bytes and 1 unit each). One `committed_changed`. Undo gives empty; redo `日本`. |
| `emoji_moves_and_deletes_whole` | `a👨‍👩‍👧b`, Right twice, `deleteBackward:` | Caret 19 = 1 + 18 bytes, unit 9. Then `ab`, caret 1. |
| `flags_and_accents_are_single_stops` | `🇯🇵🇺🇸`; `e` + U+0301 | Delete from the end leaves `🇯🇵` (8 bytes); empties the second. |
| `words_follow_appkit` | `hello, world  foo` | Right: 5, 12, 17. Left: 14, 7, 0. Measured with `nextWordFromIndex:forward:`. Also: every stop for `日本語を入力する` is a caret stop and strictly advances; do not fix the segmentation. |
| `crlf_is_one_stop` | `a\r\nb`, caret 1 | Right gives 3. `deleteBackward:` gives `ab`. |
| `breaks_become_spaces` | Mark `😀\n\v\f\r\u0085\u2028\u2029本`, selected {9,1} | `😀` + 7 spaces + `本`, selection 11 to 14 (4 + 7 bytes). From Bukko's find test. `Reject` changes nothing. |
| `limit_refuses_whole` | Limit 8, `abcdef` + `漢` | 9 bytes: refused, `Too_Long`, unchanged. A 10-byte initial text can lose a byte, not gain one, and undo returns to 10. |
| `refused_commit_ends_composition` | Limit 6, `abc`, mark `に`, insert `にほ` | `abc`, no mark, one discard, one `Too_Long`. |
| `split_surrogate_is_refused` | `a😀b`, insert at {2,0} | Unit 2 is inside 😀 (units 1 to 3): `Invalid_Range`, unchanged. |
| `commands_and_text_keep_order` | One key: `deleteBackward:`, insert `x`, `moveLeft:`, insert `y` on `ab` | `ayx`. |
| `undo_steps` | Type `a`, `b`, space, `c`; undo twice. Type `a`, Left, Right, `b`; undo | `ab `, then empty. Then `a`. |
| `selection_shrinks` | `abc`, caret 1, extend Right twice, extend Left | Anchor 1, caret 2. |
| `swap_resolves_once` | Mark `に` in A, show B; the fake context answers the discard with `insertText: に` | Commit: A `に`, B empty. Cancel: both empty. One discard. |
| `swap_inside_a_key_waits` | In one key: `insertNewline:` whose hook shows B, then insert `x` | A has `x`, B is empty, then the view is bound to B. |
| `blur_policy` | Mark, `slot_blur` with each policy, same late insert | Still attached; text kept or restored; the late insert is refused. |
| `failed_swap_changes_nothing` | Show a field active in another slot; show over a foreign session | `Busy` and `View_In_Use`; binding, text and mark unchanged. |
| `candidate_rect_on_screen` | Content rect (100,200,300,120), box {10,20,200,18}, empty | {110, 282, 1, 18}: 200 + 120 - 38. Confirmed by a probe. |
| `candidate_rect_before_paint` | Same, mark `か`, no new `layout` | Width equals the advance of `か` from `text.line_init`. |
| `second_row_rect` | Multi-line, line height 18, `a\nb`, range {2,1} | y = 200 + 120 - (20 + 18 + 18) = 264. |
| `wrapped_range_ends_at_the_row` | Range over two rows | Actual range ends at the first row's `hi`. |
| `caret_and_hit_agree` | Every caret stop of a wrapped mixed text | Hitting the caret rectangle's left edge at mid height returns the same byte. |
| `cut_needs_the_clipboard` | Failing write; then paste over the limit | Text unchanged both times, `Clipboard_Write` and `Too_Long`. |
| `allocation_failure_is_atomic` | Fail the nth allocation, for every n until success, for insert, commit, undo, layout, show | Bytes, selection, mark, revision and undo depth as before. |
| `key_equivalents_obey_permit` | `permit` false: Command V, X, Z, Shift+Z, C, A; then allowed; then Command V from the discard during `slot_blur` | Each unhandled, `permit` asked once, text, selection, history, clipboard and revision unchanged. Allowed ones edit. The late paste does nothing. |
| `destroy_is_refused_in_use` | Destroy field and slot from hooks | `Busy`; succeeds from `settled`. |

In `ime/route_test.odin`: every selector row of the table, plus `selectLeft:`, `moveleft:`, `moveLeft`
and an empty name as unknown; `range_to_bytes` against `resolve_range` for every pair 0 to 6 of
`a😀b\n` and for wrapping lengths; every `Delivery` and `Key_Route`; `snapshot` queries on an empty
session; `settled` once per outermost message and safe when it destroys the session; an empty route
giving the current results.

### Mutation controls

Each runs one named test on a private copy, first unchanged (must pass), then with one exact edit
(must fail with the named message). A build error does not count.

| Control | Edit | Failing test |
| --- | --- | --- |
| `kept-composition` | Remove the discard in the swap | `swap_resolves_once` (discard count) |
| `open-client` | Do not set the refusing flag during blur | `blur_policy` |
| `scalar-stops` | Replace the caret boundaries with scalar starts | `emoji_moves_and_deletes_whole` |
| `unsealed-typing` | Do not seal undo on a selection change | `undo_steps` |
| `stale-rows` | Answer rectangles from the old rows | `candidate_rect_before_paint` |
| `open-shortcuts` | Skip the `permit` check before a shortcut | `key_equivalents_obey_permit` |
| `corrupt-trace` | Change one `holds` value in a copied trace | Replay names the step and column |

## Verification task

```toml
[tasks."verify:text-field"]
description = "Verify the text field: input protocol, session swap, layout, undo, Quint replay, Lean and mutation controls"
depends = ["build:raven"]
run = "python -B text_field/check.py"
```

Add `"verify:text-field"` to the `depends` list of `[tasks.test]`. Add to `verify:packages`, after the
`ime` line:

```sh
production_deps text_field --require ime --require text --require pasteboard --forbid window --forbid ui --forbid bridge --forbid scene_paint --forbid surface
production_deps text_field/consumer --require text_field --require window --forbid ui --forbid bridge --forbid scene_paint
```

`text_field/check.py` follows `region_blur/check.py`: private run directory from
`scripts/odin_paths.py`, one log and exit code per command, a manifest, a check that sources did not
change, and a failure on zero or missing tests, leaks, bad frees or skips. Stages:

1. Tools, then source hygiene: `selectors.odin`, `ranges.odin` and `history.odin` import no Darwin
   package; the consumer imports none either; no test uses `system_clipboard`.
2. These lanes run at the same time, at most four processes in total:
   - Raven lane, in sequence: `lean prove`; `quint check`; directed traces; replay; 100 random traces
     of 60 steps, seed 12345, with `RAVEN_RUNNER=text_field/replay`.
   - `odin test ime` and `odin test tests/text_field`, each for `-o:none` and `-o:speed`, with `-vet`,
     `ODIN_TEST_THREADS=1`, `ODIN_TEST_INLINE=true` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`.
   - The consumer, built and run for both modes.
3. The mutation controls, at most four at a time, each in its own copy.

Raven commands stay in one lane because they share `.raven`. A failing lane must not hide the others:
wait for all, report every failure, exit 1.

The last line is `TEXT FIELD CHECK PASS` or `TEXT FIELD CHECK FAIL: <reason>`.

## Consumer migration (later slices)

Bukko files are under `odin/`, Emaki files under `odin/`.

| Consumer file | Deletes | Keeps | Tests that must still pass |
| --- | --- | --- | --- |
| Bukko `reader_window/find_native.odin` | `Find_Methods`, class installation, message wrappers, `find_single_line`, attach and detach | `find_equivalent_allowed`, `find_dispatch` policy as `key` and `equivalent` hooks | `find_native_client_lifetime`, `find_routing_matrix`, `find_hook_open_compose_dismiss_and_release`, `find_busy_detach_joins_worker` |
| Bukko `find_selectors.odin`, `find_commands.odin` | Selector switch, queue, stop search, copy, paste | Return and Escape in the `command` hook; paste while marked resolves first | `find_commands_clipboard_validation` |
| Bukko `find_geometry.odin`, `find_editor.odin` | Caret, hit, screen conversion, range checks | Strip layout, key trimming, publishing to the find owner | `find_editor_*` (4), `find_pdf_selection_composition` |
| Bukko `find_driver.odin` | Direct session access and `script_selector` | The scenario, sending the same messages | `verify:reader-find` |
| Bukko `popover_editor.odin` | Whole file except product notices | `NOTE_LIMIT`, draft state, `Refusal` to notice | `popover_note_accepts_japanese_composition`, `popover_restores_the_find_field`, `popover_owns_keys_and_presses` |
| Bukko `popover_view.odin` | Rows, wrap, caret, hit, span code | Painting from `rows`, `span_rects`, `caret_rect` | `popover_*` in `popover_test.odin`, `popover_gpu_test.odin` |
| Bukko `library_window/host.odin` | `map_selector`, `Pending_Edit`, boundary, caret, hit and screen code | Up, Down, Return, Tab, Escape routing; import and handoff gates as `permit` | `window_test.odin`: rewrite the two `map_selector` and three restore tests for the new seam, keep the rest |
| Bukko `library_window/modal.odin` | `host_modal_reset` and session reuse | One field per dialog editor, swapped by the slot | `modal_test.odin`, `library_app/cmd/preferences_test.odin` |
| Emaki `composer/native/adapter.odin`, `embedded.odin` | Method replacement, `projection_range`, screen conversion | Controller storage, using `snapshot` and `deliver` | `adapter_test.odin`, `adapter_outcomes_test.odin`, `embedded_test.odin`, `rich_query_test.odin` |
| Emaki `workspace_host/text_selectors.odin` | Message replacement table and query wrappers | Pane admission as `permit`; `client_accepts` | `test:workspace-host`, `verify:code-ime` |
| Emaki `workspace_host/text_client.odin` | Screen conversion and invalidation helpers | Pane ownership and its own detach rules | `test:workspace-host` |
| Emaki `rich_editor/native.odin`, `window.odin` | Selector names, method replacement, conversions | Bridge, projection, repair | `ime_test.odin`, `window_test.odin`, `round2` to `round4` |
| Emaki `terminal/app/native.odin` | `swap_imp`, wrappers, actions | Gate as `permit`, Return handling as `key` | `ime_commit_test.odin`, `host_r2_test.odin` |
| Emaki `mac/native.odin`, `mac/commands.odin` | `swap_imp`, wrappers, selector table | Vim and Hop routes, Save | `commands_test.odin`, `vim_native_test.odin` |
| Emaki `document_host/native/client.odin` | The second protocol implementation | Read-only surface, using `snapshot` and `Refused` | `client_test.odin` |

Visible changes for Bukko: new undo and word movement; the library field gains copy, cut and paste;
the find text keeps its scroll position when the caret moves left.

## Gekko gaps

- `window` needs an option to accept first responder without a bound session. Emaki's workspace still
  replaces `acceptsFirstResponder` for that.
- Menu validation (`validateUserInterfaceItem:`) is missing, so Edit menu items cannot be disabled.

Gekko text fields resolve Command shortcuts through `ime.command_key`. Emaki and Bukko
still need to adopt it through their Gekko pins. See [Command keys](gekko-command-keys.md).

Duplicated between Emaki and Bukko today: method replacement, selector tables, screen conversion,
clipboard commands and field swap (all covered here), and wrapped small-text painting (not covered).

## Left open

- Double and triple click selection, drag autoscroll, page movement.
- Secondary caret positions in mixed-direction text.
- Emoji panel, dictation and services have not been tried with a person at the keyboard. Offscreen
  tests use a scripted input context, so real Kotoeri behaviour needs a manual check.
- Painting, placeholder text, secure entry and accessibility values.
- Moving any consumer.

## Implementation differences

- `view_to_screen` and `screen_to_view` also handle flipped views.
- `layout` with an unchanged spec and text does not shape again.
- `slot_show` and `slot_blur` return `Busy` while a swap is running, and from `validate`.
- An edit of an oversized document that costs more than `undo_bytes` empties the history instead.
- Without a layout, Up and Down move by paragraph and keep the stop count.
- A field may be destroyed from its own `changed` hook once a swap has detached it.

## Implementation instructions

1. Run `mise run build:raven`, `test:ime`, `test:ime-multiline`, `test:text` and `verify:packages`
   once and keep the logs as the baseline.
2. Add `ime/selectors.odin` and `ime/ranges.odin` with their tests from the tables above.
3. Add `ime/geometry.odin`.
4. Add `ime/route.odin` and the three `Session` fields. `session_init_with_options` already zeroes the
   session, so an empty route is the default.
5. In `ime/appkit.odin` put the shared begin and end of an edit message into one private pair of
   procedures that apply rules 1, 2, 3 and 6. Convert `imp_insert_text`, `imp_set_marked_text`,
   `imp_unmark_text`, `imp_do_command`, `imp_cancel_operation` and `imp_key_down` to it. Keep the order
   of `pins`, `busy` and `last` changes: `test_native_selector_dispatch` checks it.
6. Add rule 4 to the query entry points and `install_routed` for rule 7. Run `test:ime` again.
7. Copy Appendix A to `text_field/slot.qnt` and Appendix B to `text_field/History.lean`. Check both.
8. Write `text_field/history.odin`. Staging allocates everything, including the joined string and the
   array slot. Publishing cannot fail.
9. Write `text_field/motion.odin`. Import `../text` as `tx` in this package: `text` is a public procedure.
10. Write `text_field/field.odin`. Its `deliver` handles `Insert`, `Mark`, `Unmark`, `Cancel` and
    `Command` itself and returns `Handled`. For `Line_Breaks.Space` replace break scalars in a copy
    before calling the session. Use one private flag for the current origin (typing, paste, undo and
    so on) so `accept` knows what to record. If undo's insertion fails, restore the selection.
11. Write `text_field/layout.odin`. Build new rows aside and swap them in only when complete.
12. Write `text_field/slot.odin`. Put the four swap steps in one procedure used by both the immediate
    and the deferred path. The field stores its slot whether active or pending.
13. Write `tests/text_field`: a rig (view class with fake `inputContext` and scripted
    `interpretKeyEvents:`, unshown window, clipboard, failing allocator), then the tests.
14. Write `text_field/replay/main.odin`.
15. Write `text_field/consumer/main.odin`: run an unattended `Text_Client` window with
    `install_class`, show a field in `init`, call `insert`, lay it out and draw its caret with
    `gpu.emit_quads` in the first frame, close, and print `CONSUMER ok=1 frames=1 code=0`. Take the
    frame flow from `tests/unattended_window/consumer/main.odin`. Import no Darwin or `vendor:`
    package.
16. Write `text_field/check.py`, edit `mise.toml`, and add a `text_field` paragraph to
    `ODIN-PACKAGES.md` and a routing section to `ime/design.md`.
17. Run `verify:text-field` and the four baseline tasks. Report anything unrun or failing. Update the
    status line of this file with what was measured.

If time runs short, keep the order above. Do not drop tests, controls or the replay to finish; report
the missing step instead.

## Appendix A: `text_field/slot.qnt`

```text
// Ownership of one native view by at most one of two fields. Tokens are distinct
// deliveries, so a lost or repeated delivery is visible in the documents.
module slot {
  type Field = { doc: List[int], mark: int }
  var op: str
  var arg: int      // target field for show, otherwise 0
  var commit: bool  // resolution policy for show and blur
  var active: int   // 0 none, 1, 2
  var pending: str  // "none", "show", "blur"
  var target: int
  var policy: bool
  var pinned: bool  // a key event is being interpreted
  var f1: Field
  var f2: Field
  var holds: int    // token the input method still holds
  var fresh: int
  var dropped: Set[int] // cancelled by policy, Escape or refusal

  pure val empty: Field = { doc: [], mark: 0 }
  pure val TOKENS = 6
  pure def settle(f: Field, keep: bool): Field =
    if (f.mark == 0) f
    else if (keep) { doc: f.doc.append(f.mark), mark: 0 }
    else { doc: f.doc, mark: 0 }
  val current: Field = if (active == 1) f1 else if (active == 2) f2 else empty

  action keep = all { active' = active, pending' = pending, target' = target, policy' = policy, pinned' = pinned }
  action store(f: Field): bool = all {
    f1' = if (active == 1) f else f1,
    f2' = if (active == 2) f else f2
  }
  action init = all {
    op' = "init", arg' = 0, commit' = false, active' = 1, pending' = "none", target' = 0,
    policy' = false, pinned' = false, f1' = empty, f2' = empty, holds' = 0, fresh' = 1, dropped' = Set()
  }
  action tag(name: str, a: int, c: bool): bool = all { op' = name, arg' = a, commit' = c }

  // Resolve the outgoing composition once, then change the owner.
  action finish(kind: str, dest: int, c: bool): bool = all {
    store(settle(current, c)),
    dropped' = if (current.mark != 0 and not(c)) dropped.union(Set(current.mark)) else dropped,
    holds' = if (current.mark != 0) 0 else holds,
    active' = if (kind == "show") dest else active,
    pending' = "none", target' = 0, policy' = false,
    fresh' = fresh
  }
  action show(dest: int, c: bool): bool = all {
    tag("show", dest, c),
    if (dest == active) all { active' = active, pending' = "none", target' = 0, policy' = false,
        f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped, pinned' = pinned }
    else if (pinned) all { active' = active, pending' = "show", target' = dest, policy' = c,
        f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped, pinned' = pinned }
    else all { finish("show", dest, c), pinned' = pinned }
  }
  action blur(c: bool): bool = all {
    tag("blur", 0, c), active != 0,
    if (pinned) all { active' = active, pending' = if (pending == "show") "show" else "blur",
        target' = target, policy' = if (pending == "show") policy else c,
        f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped, pinned' = pinned }
    else all { finish("blur", 0, c), pinned' = pinned }
  }
  action keyBegin = all {
    tag("keyBegin", 0, false), active != 0, not(pinned), pinned' = true,
    active' = active, pending' = pending, target' = target, policy' = policy,
    f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped
  }
  action keyEnd = all {
    tag("keyEnd", 0, false), pinned, pinned' = false,
    if (pending == "none") all { active' = active, pending' = pending, target' = target, policy' = policy,
        f1' = f1, f2' = f2, holds' = holds, fresh' = fresh, dropped' = dropped }
    else finish(pending, target, policy)
  }
  // setMarkedText: a new composition, or an update of the held one.
  action mark = all {
    tag("mark", 0, false), active != 0, fresh <= TOKENS, keep,
    store({ doc: current.doc, mark: fresh }),
    dropped' = if (current.mark != 0) dropped.union(Set(current.mark)) else dropped,
    holds' = fresh, fresh' = fresh + 1
  }
  // insertText: the input method delivers the token it holds, or a new one.
  action insert = all {
    tag("insert", 0, false), active != 0, keep, holds != 0 or fresh <= TOKENS,
    val t = if (holds != 0) holds else fresh
    all {
      store({ doc: current.doc.append(t), mark: 0 }),
      dropped' = if (current.mark != 0 and current.mark != t) dropped.union(Set(current.mark)) else dropped,
      holds' = 0, fresh' = if (holds != 0) fresh else fresh + 1
    }
  }
  action escape = all {
    tag("escape", 0, false), active != 0, current.mark != 0, keep,
    store({ doc: current.doc, mark: 0 }), dropped' = dropped.union(Set(current.mark)),
    holds' = 0, fresh' = fresh
  }
  action step = {
    nondet dest = 0.to(2).oneOf()
    nondet c = Set(true, false).oneOf()
    any { show(dest, c), blur(c), keyBegin, keyEnd, mark, insert, escape }
  }

  pure def countOf(l: List[int], t: int): int = l.foldl(0, (n, x) => if (x == t) n + 1 else n)
  val once: bool = 1.to(fresh - 1).forall(t =>
    countOf(f1.doc, t) + countOf(f2.doc, t)
      + (if (f1.mark == t) 1 else 0) + (if (f2.mark == t) 1 else 0)
      + (if (dropped.contains(t)) 1 else 0) == 1)
  val safe: bool = and {
    once,
    f1.mark != 0 implies active == 1,
    f2.mark != 0 implies active == 2,
    holds == current.mark,
    pending != "none" implies pinned,
    pending != "show" implies target == 0,
    pinned implies active != 0
  }
  run deferredSwapTest = init.then(keyBegin).then(mark).then(show(2, true))
    .expect(active == 1 and pending == "show" and f1.mark == 1)
    .then(insert).expect(f1.doc == [1] and f2.doc == [])
    .then(keyEnd).expect(active == 2 and pending == "none" and f1.doc == [1])
    .then(insert).expect(f2.doc == [2] and f1.doc == [1])
  run commitOnSwapTest = init.then(mark).then(show(2, true)).expect(f1.doc == [1] and holds == 0)
    .then(insert).expect(f2.doc == [2])
  run cancelOnBlurTest = init.then(insert).then(mark).then(blur(false))
    .expect(active == 1 and f1.doc == [1] and f1.mark == 0 and holds == 0)
    .then(insert).expect(f1.doc == [1, 3])
  run latestSwapWinsTest = init.then(keyBegin).then(show(2, true)).then(show(0, false)).then(keyEnd)
    .expect(active == 0).then(show(1, true)).expect(active == 1)
}
```

## Appendix B: `text_field/History.lean`

```lean
/-! Undo arithmetic for text_field/history.odin over byte lists. -/
namespace Gekko.TextField

/-- Replace `n` bytes at `a` by `new`. -/
def splice (d : List α) (a n : Nat) (new : List α) : List α :=
  d.take a ++ new ++ d.drop (a + n)

/-- Undoing an applied replacement restores the document. -/
theorem undo_apply (p old s new : List α) :
    splice (splice (p ++ old ++ s) p.length old.length new) p.length new.length old
      = p ++ old ++ s := by
  have h1 : List.drop (p.length + new.length) p = [] := List.drop_eq_nil_of_le (by omega)
  have h2 : List.drop (p.length + old.length) p = [] := List.drop_eq_nil_of_le (by omega)
  simp [splice, List.append_assoc, List.drop_append, h1, h2]

/-- Typing right after an entry equals one entry with both insertions. -/
theorem join_apply (p old s x y : List α) :
    splice (splice (p ++ old ++ s) p.length old.length x) (p.length + x.length) 0 y
      = splice (p ++ old ++ s) p.length old.length (x ++ y) := by
  have h1 : List.drop (p.length + x.length) p = [] := List.drop_eq_nil_of_le (by omega)
  have h2 : List.drop (p.length + old.length) p = [] := List.drop_eq_nil_of_le (by omega)
  have h3 : List.take (p.length + x.length) p = p := List.take_of_length_le (by omega)
  simp [splice, List.append_assoc, List.drop_append, List.take_append, h1, h2, h3]

/-- Growth past the limit is refused; shrinking an oversized document is allowed. -/
def admits (limit old new : Nat) : Bool := new ≤ limit || new ≤ old

theorem admits_bound (h : admits limit old new = true) : new ≤ max limit old := by
  simp [admits] at h; omega

theorem admits_keeps_limit (ho : old ≤ limit) (h : admits limit old new = true) : new ≤ limit := by
  simp [admits] at h; omega

/-- Drop oldest costs until the rest and the new cost fit. -/
def evict (budget new : Nat) : List Nat → List Nat
  | [] => []
  | c :: cs => if (c :: cs).sum + new ≤ budget then c :: cs else evict budget new cs

theorem evict_fits (h : new ≤ budget) (cs : List Nat) : (evict budget new cs).sum + new ≤ budget := by
  induction cs with
  | nil => simpa [evict]
  | cons c cs ih => simp only [evict]; split <;> assumption

/-- Eviction keeps a suffix, so the newest entries survive in order. -/
theorem evict_suffix (budget new : Nat) (cs : List Nat) : evict budget new cs <:+ cs := by
  induction cs with
  | nil => simp [evict]
  | cons c cs ih =>
    simp only [evict]; split
    · exact List.suffix_refl _
    · exact ih.trans (List.suffix_cons c cs)

/-- One edit removes at most `limit` and inserts at most `limit`. -/
theorem single_edit_fits (hr : removed ≤ limit) (hi : inserted ≤ limit) (hb : 2 * limit ≤ budget) :
    removed + inserted ≤ budget := by omega

end Gekko.TextField
```
