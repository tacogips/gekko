# Input method answers and one activation

Status: implementation in review for slice `gekko-ime-answers`, based on
`358310150501c6fae28e2f1970c2cc79961bb012`. The Japanese input defect remains open pending a matched Finder-sequence comparison. “Current gap” describes the base commit.

The slice has two independent parts:

- **W3, package `ime`:** the input method is told exactly once when the host ends a composition, and
  every answer it gets comes from one checked document.
- **W5, package `window`:** a Regular process keeps its activation policy, and the application asks
  for activation at most once.

## Current gap

### W3: ending a composition

| Fact | Evidence |
| --- | --- |
| `ime` never sends `discardMarkedText` itself. It only offers the call, so every host must remember it. | `ime/geometry.odin`, `discard_marked_text`; no caller in `ime/` |
| `detach` accepts a session that still has a mark and sends nothing. | `ime/appkit.odin`, `detach` ("Resolve a composition first") |
| `attach` accepts a marked session and leaves the mark, although the new input context knows nothing of it. | `ime/appkit.odin`, `attach` |
| A refused insert or mark leaves the old mark in the document and sends nothing. | `ime/appkit.odin`, `native_edit`; pinned by `ime/appkit_test.odin:414-418` |
| An unrouted session has no message boundary for `keyDown:`, `unmarkText` and commands, so there is no place for a deferred discard. | `ime/appkit.odin`, `imp_key_down`, `imp_unmark_text`, `native_command` |
| `text_field` sends the discard at once, even inside `interpretKeyEvents:`. | `text_field/field.odin:982` |
| `text_field` and `text_panes` each carry their own copy of the rule. | `text_field/slot.odin:127-130`, `text_panes/native.odin:210` |
| Emaki and Bukko carry further copies, and several places that end a composition have none. | [What the clients change](#what-emaki-and-bukko-change) |

### W3: answers

| Fact | Evidence |
| --- | --- |
| `selectedRange` answers `NSNotFound` for an attached client when the query is denied or the snapshot fails. | `ime/appkit.odin`, `imp_selected_range`; pinned by `ime/route_test.odin:230,336` |
| `hasMarkedText` returns `v.has_mark` without checking the range, while `markedRange` checks it. A malformed mark gives "yes" and "not found" together. | `ime/appkit.odin`, `imp_has_marked_text`, `imp_marked_range`; document at `ime/route_test.odin:513` |
| Each query validates only the range it returns, so a selection is reported from a snapshot whose mark is malformed. | `ime/route.odin`, `view_selected`, `view_marked`; pinned by `ime/route_test.odin:514` |
| `attributedSubstringForProposedRange:` uses the strict edit conversion. A range past the end or inside a surrogate pair gives nil. | `ime/appkit.odin`, `imp_attributed_substring`; `ime/session.odin`, `substring`; `ime/ranges.odin`, `range_to_bytes` |

Apple defines the proposed range as a proposal: the client may answer with an adjusted range and
reports it through `actualRange`.

### W5: activation

| Fact | Evidence |
| --- | --- |
| Every ordinary window sets the policy to Regular, whatever it is, and ignores the result. | `window/backend.odin`, `ak_preflight` |
| Every nonactivating window sets the policy to Accessory, so a progress window demotes a Regular application. The next ordinary window promotes it again. | `window/backend.odin`, `ak_nonactivating_preflight`; caller Bukko `library_app/cmd/object_handoff.odin:76` |
| Activation is requested in `ak_front`, before `[NSApp run]`, once per window and once per `request_focus`. | `window/backend.odin`, `ak_front`; `window/session.odin:184` (front) and `:893` (loop); `window/appkit.odin:121` |
| Every dialog forces activation with `activateIgnoringOtherApps:`. | `dialogs/native.odin:111` |

## User journey

1. A person types `にほん` in a search field and clicks another field before confirming. The first
   field keeps or drops the text according to its policy. The candidate window closes. The next key
   starts a new composition in the second field.
2. They compose in a notebook and press a shortcut that closes the pane. The preedit does not reappear
   in the next pane.
3. A field refuses a commit, for example because of a length limit. The preedit does not stay
   underlined with no input method behind it.
4. The input method asks for text around the caret, up to 100 units. It receives what exists instead
   of nothing, and conversion can use the context.
5. An application shows a progress window. Its Dock icon and menu bar stay. When the window closes,
   the editor is still an ordinary application.
6. The person starts the application and switches to another one while it loads. It asks for activation
   once. If macOS refuses, it does not ask again.

## Decisions

- **`ime` owns the discard.** A host ends the composition; the adapter notices and tells the input
  method. Hosts that keep their document outside the session say so with one call.
- **The result of a whole message counts, not each step.** A host may cancel, reset and mark again
  while it handles one Mark. If the document is marked when an accepted Mark returns, nothing ended.
- **`cancelOperation:` and `unmarkText` from the input method are its own endings.** They send
  nothing. If the host turns a refused `unmarkText` into a cancel, the host ended it, and one discard
  is sent.
- **A refused Mark always ends the composition.** The input method now holds marked text that the
  document does not have. A refused Insert does so only if a mark existed before it. An ordinary
  refused character therefore sends nothing.
- **A refusal ends the mark by keeping its text (`unmark`), and falls back to `cancel` if that is
  vetoed.** A host that already ended it in `deliver` wins; `text_field` keeps cancelling after a
  policy refusal. This also applies when an insert fails for lack of memory. `text_field` currently
  keeps the mark in that case, and its test changes.
- **`Busy` is not a refusal by the document.** It reports a nested call from a host hook. It changes
  nothing and owes nothing, as today.
- **API refusals stay state preserving.** Only the native adapter ends a mark after a refusal. A host
  that calls `ime.insert_text` directly and gets an error still has its mark.
- **After the host ended a composition inside a message, later Insert and Mark in that message are
  refused.** The input method still works on the composition that no longer exists. Accepting its text
  would duplicate it.
- **Substring clipping is separate from edit conversion.** `range_to_bytes` and `resolve_range` do not
  change.
- **`firstRectForCharacterRange:` stays strict.** The brief names only the substring query.
- **Dialogs drop activation for Regular processes only.** An Accessory process, such as a menu bar
  application, does not become active when its status menu is clicked, so its modal window would never
  become key. The brief also says that resident processes keep their behaviour. The request there
  remains, and only when the process is inactive.
- **No second window mechanism.** The first turn uses one `performBlock:` on the main run loop. There
  is no timer and no retry.

## Invariants

Input method:

1. Every host-caused end of a marked text sends `discardMarkedText` exactly once, to the input context
   of the view that held the mark.
2. An end caused by the input method sends none.
3. No discard is sent inside `interpretKeyEvents:`. It is sent when the outermost message ends, before
   `settled`.
4. While the discard is running, no native message changes the document, and none causes a second one.
5. `detach` clears the view slot before sending and does not touch the session afterwards.
6. `hasMarkedText` is true exactly when `markedRange` has a location.
7. `selectedRange` has a real location while a session is attached. A view without a session still
   answers `NSNotFound`.
8. One native query takes one snapshot. If its selection or mark is invalid, the whole snapshot is
   rejected.
9. A substring lies in the document, contains the intersection with the request, starts and ends on
   scalar boundaries, and is at most one unit wider on each side.

Window:

10. Allowed policy changes are initial to Accessory, initial to Regular, and Accessory to Regular.
    `window` never changes Regular.
11. Ordinary runs ask for activation at most once per process, only after the loop runs, only if a
    window wants it and the application is inactive.
12. A refused activation changes nothing else.
13. Unattended, resident and hidden processes behave as before.

## Packages and public API

Dependencies do not change. `ime` must not import `window`; `text_field` and `text_panes` keep importing
`ime`. The pure dialog rule belongs in `dialogs/state`.

### `ime`

New file `ime/discard.odin`:

```odin
// The host ended a composition in a document that the session does not hold.
// Several calls before the discard is sent count once. No-op while unbound.
composition_ended :: proc(s: ^Session)

// Delays the discard while the host finishes its own state. Pairs nest.
// A release without a hold is a no-op: detach sends and clears the holds.
discard_hold    :: proc(s: ^Session)
discard_release :: proc(s: ^Session)
```

New in `ime/ranges.odin`:

```odin
// The part of `value` a query may answer with. Intersects `r` with the document and widens
// both ends to whole scalars. False for a missing range, an empty one, or no overlap.
clip_range :: proc(value: string, r: Range) -> (lo, hi: int, actual: Range, ok: bool)
```

Changed behaviour, same signatures:

| Procedure | New behaviour |
| --- | --- |
| `attach` | Ends a mark that the document still has, then sends one discard to the new view unless `detach` already sent it. |
| `detach` | Sends one discard after clearing the slot if one is owed or the document is still marked. Returns `.Busy` during a discard. Emits no edit, as today. |
| `mark_text`, `insert_text`, `unmark`, `cancel` | If the call ends a mark on a bound session, one discard is owed. Outside a message it is sent before the call returns. |
| `substring` | Clips and widens; `actual` is what it returns. |
| `session_destroy` | Also `.Busy` during a discard. |

`session_reset` still refuses a marked session with `.Composing`. It ends nothing, so it sends nothing.
`cancel` followed by `session_reset` gives one discard. `discard_marked_text(view)` stays for views without
a session. A host with a session must no longer call it.

New `Session` fields, private by comment:

```odin
Discard_State :: struct {
	owed:    bool, // the host ended a composition; the input method does not know yet
	refused: bool, // the document refused a message of the input method
	sending: bool, // discardMarkedText is on the stack
	told:    bool, // detach already reported the mark that the document still has
	holds:   int,
}
Answered :: struct {sel, mark: Range} // ranges of the last valid snapshot; no borrowed text

discard:    Discard_State,
answered:   Answered, // attach sets {{0, 0}, MISSING}
generation: u64,      // one more after every accepted edit, reset and selection
```

### `window`

No public procedure or `Config` field is added. Contracts that change:

| Entry | New contract |
| --- | --- |
| `Config.activate` | The application asks to come forward on the first turn of its first running loop that wants it. Later windows are only ordered to the front. |
| `Config.nonactivating` | Shows the window without activating it. A Regular process stays Regular. |
| `request_focus` | Restores and fronts the window and its keyboard focus. In an ordinary run it no longer requests activation. |

`Backend` gets optional entries. A backend without them neither sets a policy nor activates:

```odin
Policy :: enum u8 {Regular, Accessory, Prohibited}
Activation :: struct {asked: bool} // one per process; fakes have their own

policy:     proc(b: ^Backend) -> Policy,
set_policy: proc(b: ^Backend, p: Policy), // the caller reads the policy again
app_state:  proc(b: ^Backend) -> (running, active: bool),
activate:   proc(b: ^Backend),
activation: ^Activation,
```

### `dialogs/state`

```odin
// Only an inactive accessory process has to ask: nothing else brings its modal window forward.
wants_activation :: proc(accessory, active: bool) -> bool {return accessory && !active}
```

## Mechanism

### Discard

All of this is in `ime/discard.odin`, package-private unless listed above.

```odin
still_marked :: proc(s: ^Session) -> bool {
	v, ok := query_view(s)
	return ok && v.has_mark
}

// Called by the four mutations after has_mark went from true to false.
ended :: proc(s: ^Session) {
	told := s.discard.told
	s.discard.told = false
	s.answered.mark = MISSING
	if s.view != nil && !told do s.discard.owed = true
}

// Outside every message.
flush :: proc(s: ^Session) {
	d := &s.discard
	if !d.owed || d.sending || d.holds > 0 || s.view == nil do return
	if s.pins > 0 || s.busy > 0 || s.delivering do return // the message end sends it
	send(s)
}

// lifetime: detach and destroy are refused while `sending`, so `s` survives the callback.
send :: proc(s: ^Session) {
	last := s.last
	s.discard.owed = false
	s.discard.sending = true
	discard_marked_text(s.view)
	s.discard.sending = false
	s.last = last
}

// The outermost message is ending: pins == 1, busy == 0, still pinned.
close_message :: proc(s: ^Session) {
	d := &s.discard
	if d.refused {
		last := s.last
		end_marked(s)
		s.last = last
		d.refused = false
		d.owed = true
	}
	if d.owed && !d.sending && d.holds == 0 do send(s)
}

// Keeps the text if the document allows it, otherwise restores the original.
end_marked :: proc(s: ^Session) {
	if !still_marked(s) do return
	if s.route.deliver == nil {
		if unmark(s) != .None do cancel(s)
		return
	}
	if s.route.permit != nil && !s.route.permit(s.user, .Unmark) do return
	for kind in ([2]Message_Kind{.Unmark, .Cancel}) {
		m := Message{kind = kind, selected = MISSING, replacement = MISSING, key = s.key}
		if route_deliver(s, m) == .Session {
			if kind == .Unmark do unmark(s)
			else do cancel(s)
		}
		if !still_marked(s) do return
	}
}
```

Rules for the callers:

- **Mutations.** Each wrapper reads `has_mark` before the inner procedure. Afterwards it sets `s.last`, calls
  `ended` if the mark is gone, then `flush`. It returns its saved error and does not read `s` again.
- **`query_release`.** If `pins == 1 && busy == 0 && settlement_pending`, call `close_message` first. Then
  unpin and call `settled` as today. Pure queries never reach it.
- **`message_begin`.** After the Not_Ready and Busy checks, a message during `sending` gets `.Rejected` and
  pins nothing.
- **Gate denial** (`gate.permit`): the pane owner resolves its own document. A denied Mark on an unmarked
  document sets `owed`. Every other denied message owes nothing.
- **Host denial** (`route.permit`): a denied Mark sets `refused`; a denied Insert sets it if the document
  was marked. This happens before the `message_end` that already follows a denial.
- **The two denials are separate branches**, gate first, so that the host is not asked about a message the
  gate refused. The line `if !gate_permitted(s, kind) {` must occur once in `ime/route.odin`: the control
  `open-gate` uses it as its anchor.

  ```odin
  pin(s)
  if !gate_permitted(s, kind) {
  	if kind == .Mark && !still_marked(s) do s.discard.owed = true
  	s.last = .Rejected
  	message_end(s)
  	return false
  }
  if s.route.permit != nil && !s.route.permit(s.user, kind) {
  	if kind == .Mark || (kind == .Insert && still_marked(s)) do s.discard.refused = true
  	s.last = .Rejected
  	message_end(s)
  	return false
  }
  return true
  ```
- **`native_edit`.** After the Busy check, an Insert or Mark is refused with `.Rejected` while `owed` or
  `refused` is set. Otherwise read `marked := still_marked(s)` before delivery and keep the payload length.
  Then:

  | Outcome | Effect |
  | --- | --- |
  | `None`, Insert or empty Mark | `owed = false` |
  | `None`, nonempty Mark | `owed = !still_marked(s)`; a failed host snapshot counts as marked |
  | not `None`, Mark | `refused = true` |
  | not `None`, Insert | `refused = marked` |

  A conversion failure of the native string is an outcome too. A host whose `deliver` returns `.Handled`
  but leaves an error in `s.last` has refused, because `outcome` is `s.last`.
- **`cancelOperation:` and `unmarkText`.** Save `owed` before delivery. If the document is unmarked
  afterwards and, for `unmarkText`, `s.last == .None`, restore the saved value. Otherwise leave it.
- **Unrouted sessions** use the same boundary. `imp_key_down` calls `pin` and defers `message_end`.
  `native_command` and `imp_unmark_text` lose their unrouted shortcuts.
- **`imp_key_down`, `imp_equivalent`, `native_action`** during `sending`: no route hook runs. The key and the
  action are dropped; `imp_equivalent` falls through to `super_equivalent`, which returns false for plain
  views.
- **`detach`.** After the Busy checks: `marked := still_marked(s)`, `owe := s.discard.owed || marked`, then
  `s.discard = {told = marked}`. Clear slot, `bound`, `view` and `gate`. Finally
  `if owe do discard_marked_text(view)`. That is the last statement.
- **`attach`.** Bind first. If `still_marked(s)`: remember `told`, hold `pins += 1` around `end_marked`, then
  set `owed = !told`, clear `told` and call `flush`. The pin keeps a hook from detaching the session.

If a document vetoes both Unmark and Cancel, or a host denies `.Unmark`, its mark stays. The discard is
still sent. `hasMarkedText` and `markedRange` still agree, and the next Insert replaces the mark.

### Answers

`checked_answer(s) -> (v: View, sel, mark: Range, ok: bool)` is the only source for native queries:

1. Call `query_view` once.
2. For the session document, use the index table (`units_range`). For a host snapshot, convert the
   selection and mark in **one** scan that stops at the farther end.
3. Require ordered, bounded, aligned endpoints and, if `has_mark`, a nonempty mark. Otherwise `ok` is false.
4. If valid, store both ranges in `s.answered`. The text is borrowed and never stored.

| Query | Denied, or invalid snapshot |
| --- | --- |
| `selectedRange` | `s.answered.sel` |
| `markedRange` | `s.answered.mark` |
| `hasMarkedText` | `!is_missing(s.answered.mark)` |
| substring | nil, actual `NSNotFound` |
| first rectangle | zero, actual `NSNotFound` |
| character index | `NSNotFound` |

`NSNotFound` for a view without an initialized session is a separate case from a denied query, so
`query_session` must not return nil for both. A denied query copies `s.answered` **before** `query_end(s)`,
while the session is still pinned: `query_end` can run `settled`, which may detach and destroy the session
(`ime/route_test.odin`, `test_query_edit_settles_on_final_release`).

`ended` and `composition_ended` clear `s.answered.mark`, so a denied query cannot report an ended mark.
`first_rect` and `index_for_point` compare `s.generation` before and after the geometry hook. A change makes
the answer missing.

### Clipping

For total units `n`, a request is empty if it is missing, has length 0 or has `location >= n`. Otherwise:

```
end = location + min(length, n - location)      // cannot wrap
lo  = start of the scalar containing unit location
hi  = end of the scalar containing unit end - 1
```

`clip_range` needs one scan. It computes the end as `location + min(length, max(uint) - location)` and stops
at the string end, so it need not know `n`. The session path uses the index table instead:
`table_utf16_to_byte` rounds down for `lo`; for `hi`, round down and take the next scalar boundary if the
unit was inside a pair. A differential test compares the two.

### Activation

New portable file `window/activation.odin`:

```odin
activation_step :: proc(asked, wanted, running, active: bool) -> (call, next_asked: bool) {
	return !asked && wanted && running && !active, asked || (wanted && running)
}

// Shared by the AppKit preflight and by fakes that provide a policy.
preflight_policy :: proc(b: ^Backend, nonactivating: bool) -> Failure {
	if b.policy == nil || b.set_policy == nil do return .None
	now := b.policy(b)
	if now == .Regular do return .None
	want := Policy.Accessory if nonactivating else Policy.Regular
	if now == want do return .None
	b.set_policy(b, want)
	return .None if b.policy(b) == want else .Bad_Config
}

activation_turn :: proc(b: ^Backend, wanted: bool)
```

An application that is already active on the first wanted turn counts as asked. A run that does not
want activation leaves the request available to a later one.

`ak_run_loop` schedules the turn:

- `wanted := w.config.activate && !w.stopped`. The second loop entry, `window_drain_pump`
  (`window/session.odin:942`), runs only after a stop and therefore wants nothing.
- If wanted and not yet asked, set the package variable `turn_wanted`, schedule one global block with
  `NSRunLoop.mainRunLoop performBlock:` and enter `run()`. Clear `turn_wanted` after `run()` returns.
- The block captures nothing and touches no `Window`. It calls
  `activation_turn(&appkit_backend, turn_wanted)`. A block that runs late, in the next loop, therefore uses no
  freed memory and sees the value of the current run.
- `// lifetime:` the run loop copies the block. Release the local reference after scheduling.

`ak_front` loses its activation. `resident_backend` gets `ak_resident_front`, which activates at the same
position as today if `config.activate` is set, because a resident window opens inside a running Accessory
process. Both call one shared `front_window(w, activate)`. `ak_front_hidden`, `ak_unattended_front` and
`side_native_front` do not change.

`ak_preflight` and `ak_nonactivating_preflight` keep their thread and nested-loop checks and end with
`preflight_policy`.

`dialogs/native.odin`, `focus_enter`: read the policy and `isActive`, and send
`activateIgnoringOtherApps:` only if `state.wants_activation(...)`. `focus_leave` does not change.

## Ownership and failure

| Situation | Result |
| --- | --- |
| The view has no input context | `discard_marked_text` does nothing. The debt is still cleared. |
| The input method sends Insert, Mark or Unmark during the discard | Refused with `.Rejected`; no edit, no second discard. |
| A hook destroys the session after `detach` | Safe: `detach` does not read it after sending. |
| A hook calls `detach` or `destroy` during the discard of a bound session | `.Busy`; the host retries in `settled`, as with a pinned session. |
| Unmark fails for lack of memory after a refused insert | `cancel` restores the original by a move, without allocation. |
| The host holds the discard and detaches | `detach` sends it and clears the holds; the later release does nothing. |
| A host snapshot fails or is malformed | Last valid ranges, no text. No borrowed pointer is kept. |
| `setActivationPolicy:` is refused | `.Bad_Config` before anything is acquired. |
| Activation is refused | The window stays open and usable. No retry. |
| The window stops before the first turn | Nothing is requested, and a later window may ask. |

## Models and proofs

**Lean, `ime/Range.lean`.** The clipping arithmetic must be exact. Add, over the existing `U`, `B`, `rU` and
`Valid`:

- `clipEnd loc len total := loc + min len (total - loc)`, with `clipEnd_le` and `clipEnd_no_wrap`
- `clipLo ws loc := rU ws loc`, and `clipHi ws e := if U ws (rU ws e) = e then rU ws e else rU ws e + 1`
- `clip_contains`: for `loc < e ≤ U ws ws.length`, `U (clipLo) ≤ loc` and `e ≤ U (clipHi)`
- `clip_bounded`: `clipLo < clipHi ≤ ws.length`, hence ordered byte ends inside the document
- `clip_tight`: `loc ≤ U (clipLo) + 1` and `U (clipHi) ≤ e + 1`
- `clip_exact`: on two successful `lookup`s, clipping returns the same indices

**`ime/Transaction.lean`:** no change. Acceptance, publication and notification keep their rules.

**Quint, new `ime/discard.qnt`.** This rule has nesting, deferral and several causes, so it needs a model.
`ime/composition.qnt` stays unchanged: its columns describe the document, the document rules are the same,
and its stored trace `tests/ime-mark-four.itf.json` stays valid.

- State: `op`, `arg`, `bound`, `marked`, `depth` (0..2), `holds` (0..1), `owed`, `refused`, `told`, `sent`
  (discards in this step), `due` (ghost: 1 while a host-caused end or a refused Mark is unreported).
- Steps: `enter`, `leave`, `imMark`, `imMarkRefused`, `imInsert`, `imInsertRefused`, `imUnmark`, `imCancel`,
  `hostUnmark`, `hostCancel`, `hostRemark` (cancel and mark inside one delivery), `hold`, `release`,
  `detach`, `attach`.
- `safe`: `sent <= 1`; `sent == 1` implies that a report was due before the step or became due in it, and that
  `depth == 0` afterwards;
  `due == 1` iff `owed or refused`; `bound and depth == 0 and holds == 0` implies `due == 0`; input-method
  endings never raise `due`.
- Refute `noDeferred`, `noTold` and `noRefusedEnd` to show that the interesting states are reachable.
- `ime/discard_replay` drives the real session through a fake view and a counting context, from `op` and `arg`
  alone, and compares every column except the ghost.

**Window:** `activation_step` has 16 inputs and `preflight_policy` has 6. Exhaustive Odin tables cover them.
`window/lifecycle.qnt` does not change.

## Acceptance tests

Expected values below are derived from the text, not from the implementation. UTF-16 units: `a`, `b`, `c`,
`d`, `x`, `y` = 1, `に` = 1, `😀` = 2.

New package `tests/ime_answers` (`answers_test.odin`, `rig_test.odin`) with a fake view whose `inputContext` is
a counting object. Take the class setup from `tests/text_field/rig_test.odin`. The rig records, for each
discard, the context, the message depth and whether `interpretKeyEvents:` is on the stack.

| Test | Expectation |
| --- | --- |
| `host_end_discards_once` | Mark `に`; `ime.unmark`, `ime.cancel`, and cancel followed by reset: 1 discard each. |
| `im_end_discards_nothing` | Insert, empty Mark, `unmarkText`, `cancelOperation:`: 0 each. |
| `discard_waits_for_the_message` | Host cancels inside `keyDown:`: 0 during `interpretKeyEvents:`, 1 before `settled`. Routed and unrouted. |
| `late_text_after_host_end` | Cancel in the key hook, then the input method inserts `に`: document unchanged, 1 discard. |
| `refused_edit_ends_mark` | Accept hook vetoes Commit on `ab` with mark `に`: text keeps `に`, no mark, 1 discard, `last == .Rejected`. If Unmark is vetoed too: text `ab`. If Cancel is vetoed as well: text and mark stay, `hasMarkedText` and `markedRange` agree, still 1 discard. Refused Mark without a mark: 1. Refused Insert without a mark: 0. |
| `remark_in_delivery` | Host cancels and marks again while handling Mark: 0, still marked. |
| `detach_and_attach` | Detach while marked: 1 to the old context after `bound_session` is nil. Attach to another view: mark ended, 0 to the new context. A session marked before its first attach: 1. |
| `foreign_document` | Snapshot host: two `composition_ended` calls inside a hold: 1 after release. |
| `discard_reentry` | The context sends Insert, Mark and Unmark and calls `detach` during the discard: no edit, 1 discard, `.Busy`. |
| `substring_clips` | Select 3..3 in `abcd` and send Mark `xy`: document `abcxyd`, 6 units. `{1,100}` gives `bcxyd` and `{1,5}`, because 6 - 1 = 5. The same edit range `{1,100}` is still refused. |
| `substring_widens` | `a😀b`: `{2,1}` gives `😀`, `{1,2}`; `{0,2}` gives `a😀`, `{0,3}`; `{2,2}` gives `😀b`, `{1,3}`. |
| `substring_none` | `a😀b`: `{0,0}`, `{4,0}`, `{4,1}`, `{max(uint),1}` and missing give nil and `NSNotFound`; `{1,max(uint)}` gives `😀b`, `{1,3}`. |
| `answers_agree` | Snapshot `a😀b` with mark bytes 2..5: `hasMarkedText` false, `markedRange` missing, `selectedRange` `{0,0}`. After a valid snapshot and then a denial: the previous ranges. |
| `clip_agrees` | Every range over five short documents: session and string paths give equal results. |

`window/activation_test.odin`, with the fake backend and no AppKit call:

| Test | Expectation |
| --- | --- |
| `one_policy_and_one_request` | Library, progress, editor, library in one fake process that starts Prohibited: 1 policy change (Regular), 1 activation, none before `Run_Loop`. |
| `progress_first` | Progress then library: Accessory, then Regular; 1 activation, in the second run. |
| `refused_activation_is_final` | The fake stays inactive for three runs: 1 request, every run ends without failure. |
| `refused_policy_acquires_nothing` | `set_policy` has no effect: `.Bad_Config`, no `Acquire`. |
| `activation_table` | All 16 inputs: a call only for not asked, wanted, running, inactive. |
| `stop_before_first_turn` | Stop during front: 0 requests; the next run asks once. |

`tests/dialogs/state`: `activation_rule` checks the four inputs of `wants_activation`.

Existing expectations that change because the rule changes. Each must be edited, not removed:

| Test | Change |
| --- | --- |
| `ime/appkit_test.odin:414-418` | After the vetoed commit: text still `prebase`, `selectedRange` still `{3,0}`, `last` still `.Rejected`, `markedRange` missing, 2 changes. The veto is gone when the message ends; see [Review findings](#review-findings). |
| `ime/appkit_test.odin:466` | `{2,1}` returns `😀` and `{1,2}`. |
| `ime/boundary_test.odin`, `test_surrogate_interior_is_rejected_everywhere` | The two substring cases answer `😀`; edits and `first_rect` stay rejected. |
| `ime/boundary_test.odin`, `test_substring_limits` | `{0,5}` and `{1,max(uint)}` now answer; the others still fail. |
| `ime/session_test.odin:378-380`, `test_substring_rect_and_hit` | `{0,99}` answers the whole document; `{2,1}` answers `😀`. |
| `ime/route_test.odin:230,336,438` | A denied or failed `selectedRange` gives the last valid range, `{0,0}` before any. |
| `ime/route_test.odin:339,342` | A denied or failed mark query repeats the last valid mark. Reset `s.answered` per mode or expect it. |
| `ime/route_test.odin:506` | At most 8 visits instead of 7: each of two queries scans to byte 3 and visits 4 runes. |
| `ime/route_test.odin:514` | The malformed mark invalidates the snapshot: the previous selection `{65536,0}`. |
| `tests/text_field/field_test.odin`, `allocation_failure_is_atomic`, `.Commit` | After a failed native commit: no mark, 1 discard, and the text is either the marked text or the original. The other cases stay as they are. |

### Mutation controls

In `tests/ime_answers/check.py`, through `fault_controls.gate`. Each must fail in the named test with the named
message.

| Control | Edit | Test |
| --- | --- | --- |
| `eager-discard` | In `flush`, drop the `s.pins > 0` condition | `discard_waits_for_the_message` |
| `double-discard` | In `send`, do not clear `owed` | `host_end_discards_once` |
| `silent-refusal` | In `native_edit`, never set `refused` | `refused_edit_ends_mark` |
| `split-pair` | In `clip_range`, do not widen `hi` | `substring_widens` |
| `unchecked-mark` | `hasMarkedText` returns `v.has_mark` | `answers_agree` |
| `demoted-regular` | In `preflight_policy`, drop the `.Regular` return | `one_policy_and_one_request` |
| `repeated-request` | `activation_step` never sets `next_asked` | `refused_activation_is_final` |

`text_field/check.py:285-289` must be re-anchored: `kept-composition` removes the send in `ime.detach`;
`open-client` removes the `sending` check in `message_begin`.

Two controls in `tests/text_panes/check.py:37-53` must change:

| Control | New edit | Test and message |
| --- | --- | --- |
| `open-gate` | In `ime/route.odin`, `if !gate_permitted(s, kind) {` becomes `if false {` | Unchanged: `late_text_reaches_no_editor`, `late native messages change neither revision` |
| `open-while-resolving` | Unchanged | New test `resolve_cannot_edit`, `a native edit inside resolve changes no document` |

`resolve_cannot_edit`, in `tests/text_panes/panes_test.odin`: use `marked_pair` with policy Commit, so A holds
`ab` with mark `に`. Its `on_signal` sends Insert `x` when the signal is `.Resolve`. Focus B. Expected: A is
`abに` without a mark, with 1 discard. Two details matter:

- The rig raises `.Resolve` before it ends the mark. Then `resolving` is true and `sending`, `owed` and
  `refused` are all false, so only `!p.resolving` can refuse the Insert. After the mark has ended, `owed`
  would refuse it and hide the mutant.
- The payload must differ from the mark. An accepted `に` would replace the marked `に` and leave the
  expected text.

`discard_cannot_edit` stays as an ordinary test. `sending` now guards that case first, and `open-client` is
its control.

The other text-pane controls keep their anchors, if the implementation leaves these lines as they are:

- `kept-composition`: `if document_marked(self) {` directly followed by `how := p.policy` in `imp_resign`. The hold
  goes after these two lines.
- `unclipped`: the `s.gate.clip` line in `imp_first_rect`, although that query moves to `checked_answer`.

`tests/text_field/replay_controls.py:71-73` likewise needs the `interpretKeyEvents:` line in `ime/appkit.odin`
exactly once.

## The mise task

Add to `mise.toml`, and append `"verify:ime-answers"` to `[tasks.test] depends`:

```toml
[tasks."verify:ime-answers"]
description = "Verify that a composition the host ends is discarded once, that input method answers agree, and that a process keeps its policy and asks for activation once, with mutation controls"
depends = ["build:raven"]
run = "python -B tests/ime_answers/check.py"
```

Add to `check-runner.toml`:

```toml
# Its control copies link every top level directory.
[tasks."verify:ime-answers"]
reads = ["."]
```

`tests/ime_answers/check.py` follows `tests/gekko_ax/check.py`: one build per package and mode, modes from
`check_modes.modes()`, tests selected at run time with `gate_verdicts.selection_argv`, work through
`check_runner.parallel`, evidence under `raven_output.home()`. It runs:

| Package | Tests | Extra flags |
| --- | --- | --- |
| `tests/ime_answers` | all | `-define:ODIN_TEST_INLINE=true` |
| `ime` | every changed test above | `-define:ODIN_TEST_INLINE=true` |
| `tests/text_field` | `swap_resolves_once`, `blur_policy`, `allocation_failure_is_atomic`, `unmark_validator_veto_cancels_composition`, `unmark_allocation_preserves_composition`, `swap_reserves_view_during_discard` | as `TEST_FLAGS` in `text_field/check.py` |
| `tests/text_panes` | `focus_commits_then_moves`, `refused_commit_cancels`, `stuck_client_keeps_focus`, `discard_cannot_edit`, `resolve_cannot_edit` | `-define:ODIN_TEST_INLINE=true` |
| `window` | all of `activation_test.odin`, `refocus_reuses_live_window` | `-define:ODIN_TEST_INLINE=true` |
| `tests/dialogs/state` | `activation_rule` | none |

The models and proofs run in `verify:formal` and are not repeated. The driver calls
`formal_part.proved("ime/Range.lean")` and
`formal_part.replayed("ime/discard.qnt", "ime/discard_replay", samples=1000, traces=1000)`, which only check that
they are registered. The task opens no window, activates nothing and needs no `screen` lock.

## Implementation steps

After every edit run the prebuild typecheck from the brief. Do not use a build to find type errors.

1. Write `ime/discard.qnt`. Run `bin/raven quint verify ime/discard.qnt --invariant safe` and the three
   refutations. Add the theorems to `ime/Range.lean`. Do not start the Odin code before both pass.
2. `ime/session.odin`: add the types and fields. Raise `generation` in the four mutations, `session_reset` and
   `session_select`. Change the four wrappers.
3. Add `ime/discard.odin`. Every procedure that calls out needs a `// lifetime:` comment on `s`.
4. `ime/route.odin`: change `query_release` and `message_begin`. Re-anchor `open-gate` in the same step, because
   `verify:text-panes` checks its anchor even without controls.
5. `ime/appkit.odin`: change `attach`, `detach`, `imp_key_down`, `native_command`, `native_edit`,
   `imp_unmark_text`, `imp_equivalent` and `native_action` as listed under Mechanism.
6. `ime/ranges.odin`: add `clip_range`. `ime/session.odin`: use the table variant in `substring`.
7. `ime/route.odin`: add `checked_answer`. Route all six queries in `ime/appkit.odin` through it. Delete
   `view_selected` and `view_marked` if nothing uses them.
8. `text_field/field.odin`, `resolve_now`: `discard_hold`, `resolve_quiet`, `discard_release`, then `notify`. Release on
   the error path too. Delete the explicit discard and the `refusing` field with its check in `route_permit`.
9. `text_field/slot.odin`, `slot_swap`: hold before `resolve_quiet`; release if it fails; otherwise `ime.detach`
   sends. Delete `was_composing` and the explicit discard.
10. `text_panes/native.odin`, `imp_resign`: inside the marked branch, after `how := p.policy`, hold the bound
    session before `resolve_mark`. If the document was
    marked and no longer is, call `composition_ended`: `owed` makes this idempotent for a session that
    already reported it. Look the pane and the bound session up again before the release, because
    `client.resolve` may have changed both. Release on the stuck path too. Delete the explicit discard.
11. `text_field/replay/main.odin`: the `escape` row sets `g.holds = 0` itself, because `cancelOperation:` sends no
    discard now. `text_field/slot.qnt` does not change.
12. Add `ime/discard_replay`. In `raven.json` add
    `"ime/discard.qnt": {"verify": ["safe"], "refute": ["noDeferred", "noTold", "noRefusedEnd"], "traces": 1000}`
    under `models` and `"ime/discard_replay": {"inputs": [], "models": ["ime/discard.qnt"]}` under `replays`. Confirm
    with `bin/raven verify --list` that `ime/replay` still pairs with `ime/composition.qnt` only.
    `scripts/formal_part.py` refuses untracked files ("is untracked"). The new model and replay must therefore be
    in the Git index before `verify:ime-answers` can pass. The worker does not commit; if staging is not
    allowed either, report it and let the coordinator stage them.
13. Add `window/activation.odin` and the `Backend` entries. Change `ak_preflight`, `ak_nonactivating_preflight`,
    `ak_front`, `ak_run_loop` and `resident_backend`. Set the new entries in `appkit_backend` and
    `retained_backend`. The copy in `run_appkit` shares the `activation` pointer.
14. `window/fake.odin`: add `Set_Policy` and `Activate` to `Fake_Op`, and scripted `policy`, `active`, `refuse_policy` and
    `activation` to `Fake`. The entries stay nil unless a test calls `fake_activation(f)`, so existing ledgers do
    not change. `run_loop` calls `activation_turn` after noting `Run_Loop` and before `loop_script`.
15. `dialogs/state/state.odin` and `dialogs/native.odin`: add and use `wants_activation`.
16. Write the tests, including `resolve_cannot_edit`, change the listed expectations, re-anchor the controls, and
    add the driver, the task and the runner entry. Add `"tests/ime_answers/check.py"` to `GATES` in
    `tests/check_modes/check.py`.
17. Update the contracts in prose: `ime/design.md`, `window/design.md:50`, the comments on `Config.activate`,
    `Config.nonactivating`, `request_focus`, `attach`, `detach`, the dialog note in `README.md`, and in
    `docs/migration/gekko-text-panes.md` the discard in `resignFirstResponder` and the test of `open-while-resolving`.
18. Run, in this order: the prebuild typecheck; the safety check with the base commit;
    `mise run verify:safety`; `ODIN_CHECK_CONTROLS=1 mise run verify:ime-answers`; `verify:text-field` and
    `verify:text-panes`, also with `ODIN_CHECK_CONTROLS=1` because their controls change;
    `bin/raven verify ime text_field text_panes`; `test:ime`, `test:ime-multiline`,
    `verify:packages`, `verify:check-modes`. `test:window`, `verify:dialogs` and `verify:resident-window` need the screen; if they cannot run, say so. Leave the complete `mise run check`
    for the final version.

`needs-build.txt` should name `ime`, `window` and `tests/ime_answers`: Objective-C encodings and the run loop
block can only be judged by running them.

## What Emaki and Bukko change

Read at Emaki `69a548ae` and Bukko `42762d2f`, both under `odin/`. A client that
upgrades Gekko without these edits still works: each explicit call then sends one extra discard.

### Emaki

| File | Change |
| --- | --- |
| `composer/native/adapter.odin:148` | Drop the call; `ime.detach` sends it. |
| `composer/native/adapter.odin:171` | Replace with `ime.composition_ended(&a.session)`: the document is outside the session. |
| `mac/vim_native.odin:108` | Drop, with the `in_native` bracket around it, if `finish_mark` ends the session's mark. Otherwise use `composition_ended`. |
| `rich_editor/window.odin:277` | Drop; `ime.detach` sends it. |
| `rich_editor/window.odin:411` | Drop if `bridge_sync` ends the session's mark; otherwise use `composition_ended(&h.bridge.session)`. |
| `rich_editor/native.odin:160-166` | No edit. The quiet `unmark` sent nothing before and is now reported. |
| `terminal/app/hooks.odin:196` | Drop, together with `discard_pending` (`hooks.odin:181,199,222`, `host.odin:128`). `close` cancels the projection first, so it must call `composition_ended` there. |
| `terminal/app/host.odin:478` | Replace with `composition_ended` on the projection's session. |
| `workspace_host/text_client.odin:17,101,126-128` | Drop `discard_pending` and the call, once every pane kind above reports its end. |
| `workspace_host/activate.odin`, call in `schedule.odin:173` | Delete `activation_step`, `activate_once` and `activation_done`. Set `Config.activate` for ordinary runs; smoke and unattended runs leave it false. |
| `file_window/host_darwin.odin:141` | Set the policy only if it differs. |
| `file_window/host_darwin.odin:192` | Drop the forced activation, or move the window to `gekko/window`. This host does not use Gekko's window, so Gekko cannot do it. |

### Bukko

| File | Change |
| --- | --- |
| `split_window/route.odin:97-105` | Drop `composing` and the call; `ime.detach` sends it. |
| `split_window/route.odin:130-132`, `view.odin:141,315`, `window.odin:167-172` | Drop `discard_mark` if the bridge ends the session's mark when it synchronises; otherwise replace the call with `composition_ended(&h.bridge.session)`. |
| `library_window/host.odin:1098,1377,1438`, `library_window/modal.odin:116`, `reader_window/find_native.odin:78,212`, `find_commands.odin:26`, `popover_editor.odin:53-58`, `popover_recover.odin:44-46` | No discard exists here today. Nothing to add where the code ends the session's own mark or detaches. |
| `library_app/cmd/object_handoff.odin:76` | No edit. The progress window no longer demotes the application. |
| The policy forwarding in the hand-run driver (`TRY_KEEP_POLICY`) | Drop. |
| Tests that set Accessory themselves, such as `canvas_window/host.odin:810` | Keep. A nonactivating window leaves Accessory alone. |

Both clients must check one thing: a key hook that ends a composition should answer `.Consumed`. If it
answers `.Interpret`, text that the input method sends for that key is refused.

## Gekko gaps

Needed API that this slice adds: `composition_ended`, `discard_hold`, `discard_release`, `clip_range`.

Duplicated between Emaki and Bukko, and candidates for later slices:

- **"Detach, then discard if it was composing"** in `rich_editor/window.odin`, `composer/native/adapter.odin`,
  `terminal/app/hooks.odin` and Bukko `split_window/route.odin`. This slice removes the need.
- **"Losing focus ended the composition"** as a comparison before and after `configure`, in Emaki
  `rich_editor/window.odin:405-411` and Bukko `split_window/view.odin:308-316`. The shared editor bridge should
  report it.
- **`detach_pending` with a retry on unwind** in both clients. `text_field.Slot` already defers a swap; a
  session-level equivalent is missing. Suggested: `ime.detach_when_idle(view)`.
- **A file window with its own `NSApplication` handling**, Emaki `file_window/host_darwin.odin`. It needs a
  `gekko/window` mode for a hidden window with a Prohibited policy.

## What the A/B run proves

Eight hand runs compared the current policy switching with a build that kept the policy.

- All six standard runs composed in all three places, three with the switch off and three with it on: 7
  Mark and 0 Insert each.
- Runs 1, 4, 5 and 7 needed an explicit activation before the covered notebook could be clicked.
- Run 8, switch off and after a click on the Finder desktop, failed in the last search field: 0 Mark, 4
  Insert. Frontmost, active, policy and input source were the same as in the runs that worked.
- Every run logged `error messaging the mach port for IMKCFRunLoopWakeUpReliable`.

**The run does not show that the policy change causes the Japanese input defect, nor that keeping the policy
fixes it.** The defect did not appear in the standard runs with the old behaviour. The one failure used the
old behaviour, but nothing recorded separates it from the successes, and no matching run with the switch on
exists. W5 is justified because it removes a needless side effect on the whole process. The defect stays
open, and this slice must not be reported as its fix. W3 is a correctness fix of its own and has not been
tested against that defect either.

## Left open

- The cause of run 8. The next step is a repeat of the Finder sequence with the switch on and off, several
  times each.
- A composition in one view that ends during a key event of another view. The order is guaranteed per
  session only.
- A key hook that cancels and then answers `.Interpret` loses the text of that key.
- A host that denies `.Unmark` in `permit` keeps its mark after a refusal and must end it itself.
- `firstRectForCharacterRange:` still refuses ranges outside the document.
- `Busy` refusals of nested messages leave the mark in place.
- A resident process may still ask for activation once for every window it opens.
- No real input method takes part in the tests. After the merge, one hand run with Japanese input must
  repeat steps 1 to 3 of the user journey.

## Review findings

The first review raised two blockers and one note. The probes ran on a scratch copy of the base with
`-o:none`. Logs and the added test lines are in `revision-logs/` in the notes folder of this slice.

1. **Text-pane controls: correct.** Splitting `message_begin` removes the `open-gate` anchor, and the `sending`
   check hides the `open-while-resolving` mutant from `discard_cannot_edit`. Both are redirected under
   [Mutation controls](#mutation-controls). On the base, `resolve_cannot_edit` passes, and it fails with its
   message once `!p.resolving` is removed. With the new `ime` code this still has to be shown.
2. **`ime/appkit_test.odin:414-418`: not correct; the expectation stays.** The review assumes that
   `free_rec.deny` is still true when the message ends. It is not: `conversion_free_observer`
   (`ime/appkit_test.odin:67-83`) sets `deny = false` when the converted string is freed. `native_edit` frees it
   before its deferred `message_end`, so `close_message` calls `unmark` with the veto gone. In the probe, `deny` was
   false after `insertText:`, and an `unmark` at that point gave `prebase`, a missing `markedRange`, selection
   `{3,0}` and 2 changes. Keeping the old assertions would fail with the new code.
   The general rule in the review is right: if every kind is vetoed, the mark stays. `refused_edit_ends_mark`
   now covers that case.
3. **Lifetime of a denied query: correct.** The rule is now under [Answers](#answers).
