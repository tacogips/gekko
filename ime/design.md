# AppKit text input for Gekko views

A custom NSView or MTKView subclass installs the adapter once. Each attached instance has an independent single-line UTF-8 editing session. The session includes provisional text, so drawing, accessibility queries from the input method and candidate positioning see the same revision. The host owns focus, layout, undo, key bindings and Metal drawing. The adapter creates no window or event loop.

This is a design for Odin dev-2026-12 on macOS. Proposed files inside `ime/` are `session.odin` for the portable state transitions, `appkit.odin` for native dispatch, package tests, `composition.qnt`, `replay/main.odin` and `Range.lean`. Only the runner imports Raven. Use `import text "../text"` without modifying the text package.

## Behavioral evidence

| Rust source inspected locally | Contract carried into the port |
| --- | --- |
| Cargo registry `gpui-pre-macos-0.3.14/src/window.rs`, view declaration and lines 3657–3816 | Install the protocol and methods on the view class. Extract the string from attributed input, advertise no marked attributes, ask the current handler for selection, mark, substring and geometry. Missing ranges are invalid, missing geometry returns zero. GPUI routes commands back to key bindings. Gekko exposes the selector to the host. |
| `../emaki-legacy/crates/emaki-gpui/src/kit/input.rs`, lines 840–898 | Explicit document replacement takes priority over composition, then selection. Translate the new selection against the inserted text. Commit moves the caret to the end. Unmark only clears composition. |
| Same file, `ime_mark_and_commit_use_utf16_and_history` and `bounds_for_range` | Replacing the emoji in `a😀b` with marked `猫` then committing `犬` yields `a犬b`. Empty preedit can delete the target. The editor owns history and resolves geometry from layout. Expose each successful edit separately for that purpose. |

Emaki's conversion helpers floor and clamp. Gekko uses exact boundaries for native requests. Other deliberate choices are rollback on cancel, handling selection-only updates even when bytes match, and using the single-line domain by default. These are adapter policies.

## Installation and lifetime

Use `vendor:darwin/AppKit`, `core:sys/darwin/Foundation`, `core:sys/darwin/ObjectiveC`, CoreGraphics and Odin intrinsics. Inspect `.raven/bindings/AppKit/NSText.odin` lines 1534–1565 and `NSResponder.odin` for signatures. Import toolchain packages directly.

1. On the main thread the host calls `objc_allocateClassPair` with its chosen view superclass. Call `install(cls)` on this fresh, unregistered subclass before `objc_registerClassPair`. Add a private pointer ivar with encoding `^v`, pointer size and log2 alignment. Add `objc_getProtocol("NSTextInputClient")` with `class_addProtocol`, then all methods below with `class_addMethod`. Include `acceptsFirstResponder` returning true for a bound view. Inherited implementations may be overridden. Fail on nil, missing protocol, collisions or any failed addition. Never replace an existing local method. Discard a partially built pair via `objc_disposeClassPair` and start fresh. The host registers only on complete success. Registered classes and IMP code live for the process.
2. Use typed `proc "c"` entry points with self and SEL first. Restore Odin context before using runtime services. Match native BOOL, unsigned `NS.UInteger`, by-value `NS._NSRange`, CG.Point, NS.Rect, nullable range pointers and object returns. Use matching runtime encodings, checking against NSTextView and NSResponder method metadata. Never cast a rectangle result to an object or manually guess struct-return dispatch.
3. `init(&session, bytes, selection, hooks, user, allocator)` copies validated bytes and builds an owned index. `attach(view, &session)` checks installed class layout, initialization and one-to-one binding. Store a nonretained raw pointer in the ivar, accessed by verified ivar offset. No global current editor. The caller keeps the view alive and the session address, allocator and hook context stable. No copying initialized owners. All access is main-thread only.
4. `detach(view)` clears the slot and backlink before releasing any storage. It emits no edit. Resolve composition explicitly before focus transfer or teardown. Detached queries return the missing values below and mutators do nothing. `destroy` refuses a bound or busy session, otherwise destroys live and saved tables, frees buffers with their original allocator and zeros the owner. Repeated cleanup is harmless. Detach before releasing the view. No implicit dealloc callback into a possibly dead Odin owner.

## Editing contract

A snapshot owns bytes, a matching `text.Index_Table` and half-open byte selection `[s,e)`. A session adds an optional nonempty byte mark, an optional original snapshot, hooks and last status. `read` borrows the current snapshot until the next successful change or destruction. `reset` atomically copies a new host document and selection only while idle. Host edits during composition must first commit, unmark or cancel.

For multiline editors, use `session_init_with_options` with `Options{multiline = true}`. The same validated hard-break policy applies to initial text, reset, marked text, and insertion; the default `session_init` remains single-line. `text.index_table_init_multiline` provides scalar-boundary byte/UTF-16 mapping without changing the line shaping API.

An optional `Options.accept` hook receives the change kind and borrowed old and proposed views after staging succeeds and before publication. Returning false rejects the transition without a changed notification or loss of composition. Do not retain the views or re-enter session mutations from the hook. The normal `changed` hook follows an accepted transition. `session_reset` is a host-driven synchronization operation, rejects active composition, and does not invoke either hook; use it to reflect a separate edit or accepted submission.

Use synchronous hooks `changed(user, kind, old, new)`, `command(user, sel) -> handled`, `caret(user, snapshot, byteRange) -> (screenRect, actualBytes, ok)` and optional `hit(user, snapshot, screenPoint) -> (byte, ok)`. One notification per accepted mark or insert, including identical bytes, and per effective unmark or cancel. Publish first, keep old data alive through delivery, then release superseded storage. Borrowed arguments cannot escape. The notification cannot veto. A host needing deferred work copies data. Guard mutations, detach and recursive hook calls during delivery or staging. Pure range queries see the last published snapshot. Reject nested edits with Busy. Never hold a mutation guard across event interpretation, which must call back into the client. Pin the binding separately until key dispatch returns.

### Input validation

- Accept NSString subclasses and NSAttributedString subclasses via `isKindOfClass:` and the latter's `string`. Reject nil and unrelated objects. Borrow native arguments only for the call. Check UTF-16 length against `text.MAX_TEXT_BYTES` before allocating. Copy with explicit lengths, e.g. read UTF-16 units with `getCharacters:range:`, validate pairs, count UTF-8 bytes with a checked bound, then encode. Preserve NUL, literal U+FFFD and normalization. Reject lone surrogates and lossy conversions. Never scan a C string for length.
- Build tables with `text.index_table_init` and pair each success with one `text.index_table_destroy`. Reject hard breaks, malformed UTF-8 and oversized inputs. Validate host byte endpoints by bounds and exact byte → unit → byte round trip. Scalar boundaries suffice here. Visual caret stops remain a layout concern.
- Let missing be `{NS.UInteger(NS.NotFound), 0}`. Test location against Foundation's signed-maximum sentinel before any cast or addition. Ignore length for that sentinel. Missing replacement selects the current mark if present, else selection. Missing relative selection means caret at payload end. Missing query ranges fail. An explicit zero length is an insertion point. An unsigned maximum location is out of bounds.
- For a concrete range `(l,n)` against U units require `l ≤ U`, then `n ≤ U-l` in unsigned arithmetic. Only then form the end and narrow. Require `text.scalar_for_unit` success at both endpoints and use the corresponding `table.bytes`. The total conversion routines alone can silently floor a surrogate interior. Resolve replacement against the pre-edit document and relative selection against the payload, even when replacement is explicit.
- For target `[a,b)`, old byte length D and payload length P, require `P ≤ MAX_TEXT_BYTES - (D - (b-a))`. Stage prefix, payload and suffix in fresh storage, build the new table and validate all resulting offsets before swapping. Never initialize a table over a live owner. On bad input, overflow, allocation or native conversion failure, free staging only. Preserve bytes, selection, mark and rollback state, emit no change and return a typed error. Void IMPs record the outcome for host inspection. Keep query failures separate from edit status. No panic or exception crosses the ABI.

### Transition rules

| Selector or API | Successful effect |
| --- | --- |
| `keyDown:` | For one nonnil event call the view's `interpretKeyEvents:` once with a singleton NSArray. No parallel character insertion or second dispatch to super. Reject recursive keyDown. |
| `setMarkedText:selectedRange:replacementRange:` | Splice as above. For nonempty P mark `[a,a+P)` and select `[a+i,a+j)` for relative byte selection `[i,j)`. Move the original idle snapshot into rollback storage on first mark. Keep it through updates. An explicit target outside the previous mark leaves untargeted bytes in place and only the new span marked. |
| Empty marked payload | Delete the resolved target, collapse at a, clear mark and discard rollback. This ends the session's composition even when the target was empty. |
| `insertText:replacementRange:` | Commit the splice once, collapse at `a+P`, clear mark and discard rollback. Empty commit deletes the target. No follow-up insertion on unmark. |
| `unmarkText` | Keep visible bytes and selection, clear mark and discard rollback. Idle is a no-op. |
| `cancelOperation:` or `cancel` | While marked restore the original bytes, table and selection by move, clear mark and release the provisional snapshot. This undoes the entire series including explicit retargeting. Idle API cancel is a no-op. Idle native Escape goes to the command hook. |
| `doCommandBySelector:` | Route `cancelOperation:` through the same cancel path. Pass other nonnil selectors once to the host, including delete, movement and newline. An unhandled command leaves state unchanged. Never perform an arbitrary selector on self. Host changes can be queued until dispatch unwinds. |

### Native queries

Each native query checks selection and mark together from one document snapshot. A valid selection has a UTF-16 location, and `hasMarkedText` agrees with `markedRange`. A denied or invalid snapshot falls back to the last checked ranges, initially a caret at zero and an absent mark. A detached view reports missing ranges. Geometry and substring queries require a valid snapshot. Substrings intersect the proposal with the document and widen to whole scalars. `actualRange` reports the resulting UTF-16 span. Edit and rectangle ranges still require exact endpoints. `validAttributesForMarkedText` returns an empty NSArray. The substring is a copied, unstyled NSAttributedString created with explicit byte lengths and returned at +0 under the caller's autorelease pool.

Host unmark and cancel, refusal of a native composition edit, and detaching with a mark or pending report arrange one `discardMarkedText` for the view's context. The outermost native message sends the report after key interpretation and before `settled`. An input-method commit, unmark or cancel sends no report of its own. A host that owns its document calls `composition_ended` when it ends a mark. `discard_hold` and `discard_release` let a host finish updating its state before notifying. A detach clears the binding before sending.

`firstRectForCharacterRange:actualRange:` accepts a valid span including an end caret. The host supplies the first covered fragment or caret in AppKit screen points, using view-to-window and window-to-screen conversions for real layout. Require finite components, nonnegative sizes and an aligned actual prefix of the request, nonempty for nonempty requests. Return zero rect on failure. For both selectors initialize a nonnil out pointer to missing and overwrite on success with the actual UTF-16 range. `characterIndexForPoint:` rejects nonfinite screen points, missing handlers and invalid byte hits with NSNotFound, otherwise returns the exact unit offset.

## Acceptance tests

Run native tests on the main thread in an autorelease pool. Register a uniquely named private NSView subclass, instantiate two windowless views and dispatch through typed Objective-C messages. Assert protocol conformance, selector availability, range and rect ABI results, instance isolation, installation collision failure on a disposable class, double attach rejection and inert calls after detach. Override only the test view's `interpretKeyEvents:` to inspect the singleton synthetic NSEvent and synchronously send scripted protocol messages. Invoke `keyDown:` directly. Count interpretations, command selectors and notifications. Never activate an app, post an event, use the system event queue or open a window. This checks the adapter boundary independently of the installed keyboard or IME.

- Start with `a😀b`, selection bytes [1,5), units [1,3). Mark plain `に`, update with attributed `にほん` using missing replacement and relative units [1,3). Expect `aにほんb`, mark bytes [1,10), selection bytes [4,10), native selection [2,4). Commit `日本` to get `a日本b`, caret byte 7, unit 3. Repeat with unmark and cancel separately. Check the Rust cat/dog fixture and reversed plain/attributed roles.
- Exercise same-text reselection, explicit zero-length and disjoint replacements, empty mark and commit, repeated endings, emoji payload selection, combining marks, embedded NUL and literal replacement characters. Test substring and fixed screen rect with null and nonnull out pointers, failed hit and invalid geometry.
- Reject unit 2 inside the initial emoji, split payload pairs, past-end and wrapping lengths, bad host byte offsets, malformed strings, hard breaks and size overflow. Inject allocation failures through each staging step. Compare the full prior state and callback count, then cancel to verify rollback survived. Track leaks and bad frees across repeated attach, update and destroy cycles.

## Bounded composition model and replay

In `composition.qnt` fix outer text to `a` and `b`. Encode the middle token as an integer for empty, 😀, に, にほん or 日本 with unit widths 0, 2, 1, 3, 2. Start with emoji selected. Store token, selection endpoints, mark endpoints (both −1 when absent), saved token and selection (−1 when absent), last op, argument, result and effect kind. All offsets are document units in 0…5. Keep prior semantic fields for transition assertions. Use finite choices only.

Choose mark/update, commit, empty mark, unmark, cancel, command, select-middle while idle, explicit whole-middle replacement and invalid attempts. Enable default splices only when the resolved target is the whole middle. Vary relative selection between end, full and a valid interior caret for kana. Invalid fixtures include past-end, split emoji and bad relative selection. Leave arbitrary retargeting to native and unit tests.

`safe` checks aligned ordered bounded endpoints, mark iff saved state exists, nonempty marked middle containing selection, unchanged original backup through updates, exact cancel restoration, unmark preserving bytes and selection, commit ending at payload end, and rejection preserving semantic state with no effect. Check effects against operation and prior state, including idle endings.

Mirror `ui/replay/main.odin` and pinned `vendor/raven/replay/main.odin` with `q.Model(Sut)` from `../../vendor/raven/quint-odin`, selector `op`. Validate argument domains, drive production session procedures from op and argument alone, capture observed prior state and hook effects, compare every column including init with `matches`. Inspect rollback via a read-only projection. Reject unknown actions, malformed traces or mismatches. Destroy each trace's state, release temporary storage and check the tracking allocator. Use exit 0 for success, 1 for divergence, 2 for usage and 3 for memory errors. Never restore state from expected columns.

## Lean proof obligations

Use a standalone `Range.lean` with the scalar width pairs of `../text/Index.lean` and Nat prefix sums. Prove strict growth on valid indices by positive widths. Define exact lookup by prefix equality and prove soundness, uniqueness and round trip including the terminal prefix. Prove that the subtraction guard implies a bounded sum and ordered exact unit endpoints yield ordered byte endpoints in [0,D]. A surrogate interior has no matching prefix.

Decompose the old scalar list at the two accepted indices. By prefix additivity prove the splice length is `D-(b-a)+P`, bounded by the cap, and that both translated relative boundaries are prefixes in the result with `a ≤ a+i ≤ a+j ≤ a+P ≤ newLength`. Derive the collapsed commit and empty cases. Model missing separately from arithmetic. Prove rejection is identity on semantic state and rollback restores a valid snapshot. No admitted lemmas. These are mathematical range guarantees conditional on correct decoding and table construction. ABI correctness, allocation and Odin correspondence require tests.

## Planned verification

Run from the checkout root in the pinned mise environment, sequentially in the foreground. The existing `build:raven` task produces the local CLI. As in `vendor/raven/cli/quint.odin`, replay builds under `.raven` and the CLI prints the ITF directory. Preserve complete stdout and stderr plus each terminal exit status in separate logs under `.raven/`. Treat missing completion or any nonzero status as unverified.

```sh
mise run build:raven
odin test ime -out:.raven/ime-test
.raven/raven quint check ime/composition.qnt
RAVEN_RUNNER=ime/replay .raven/raven quint test ime/composition.qnt safe 100 60 12345
.raven/raven lean prove ime/Range.lean
root="$PWD"
mkdir -p .raven/ime-tlc
(cd .raven/ime-tlc && "$root/.raven/raven" quint verify "$root/ime/composition.qnt" --backend tlc --max-steps 4 --invariant safe)
```

Seeded replay samples implementation behavior. Depth-four TLC checks only a bounded prefix of the finite model. Neither substitutes for the Lean proof or native selector tests.

## Routing

A host that owns more than the session document routes native messages with `Route`
(`route.odin`), set while the session is unbound. An empty route is the behaviour above.

- `permit` runs before any conversion. `deliver` runs after it with the guard down and the
  session pinned, and answers `Session`, `Handled` or `Refused`.
- An edit message that arrives while busy or during `deliver` records `Busy`.
- `snapshot` answers the queries for a host whose document the session does not hold.
- `key` decides whether a `keyDown:` is interpreted, consumed or forwarded.
- `install_routed` adds `performKeyEquivalent:` and the standard edit actions. `permit` is asked
  before the edit actions but not before `equivalent`, so a host can handle its own shortcuts
  while edits are refused. An `equivalent` that edits must check its own permit.
- `settled` runs once after the outermost edit message, key event, equivalent or action.
  It may detach and destroy the session.

`selectors.odin` (command names and shortcuts) and `ranges.odin` (UTF-16 and byte ranges)
have no platform import, so editors with their own storage share them. `geometry.odin`
converts between view and screen points and notifies the input context.

## Command keys

```odin
command_key :: proc(event: rawptr) -> (key: rune, ok: bool)
```

On the main thread, pass a borrowed `NSEvent` from a key hook. AppKit retranslates
its key code in the current keyboard layout with Command and the event's Shift.
The caller checks the flags for Command, Shift or other modifiers. Control, Option,
Caps Lock and Function are ignored by the translation.

The result is one non-surrogate UTF-16 unit converted to lowercase, including
non-ASCII letters. A missing event, another Objective-C object, an event other than
key down or key up, a missing string, a string of another length or a lone surrogate
returns `0, false`. The procedure makes no Odin allocations and releases AppKit's
temporary string before returning.

For example, a `window.Key` hook can route Command-S this way:

```odin
if .Command in k.modifiers && .Option not_in k.modifiers && .Control not_in k.modifiers {
	key, ok := ime.command_key(k.event)
	if ok && key == 's' {
		// Dispatch Save or Save As according to k.modifiers.
	}
}
```

### What callers must know

Measured with the layouts of this Mac and an ANSI keyboard type:

| Layout | Plain Z V Q S 1 2 [ | `command_key` |
| --- | --- | --- |
| ABC | `z v q s 1 2 [` | `z v q s 1 2 [` |
| Dvorak | `; k ' o 1 2 /` | `; k ' o 1 2 /` |
| Dvorak - QWERTY Command | `; k ' o 1 2 /` | `z v q s 1 2 [` |
| Russian | `я м й ы 1 2 х` | `z v q s 1 2 [` |
| Greek | `ζ ω ; σ 1 2 [` | `z v q s 1 2 [` |
| Kana | `つ ひ た と ぬ ふ ゛` | `z v q s 1 2 [` |

- **Shift with digits and punctuation depends on the layout.** Shift-Command-/ is `/` on ABC and `?`
  on Russian, Greek and Kana. A caller with such a shortcut accepts both. Letters are safe.
- **French needs Shift for digits.** Command with the 2 key is `é`; with Shift it is `2`. This is why
  Shift is applied.
- **Keys without a letter** (arrows, Return, Escape, function keys) give control characters, for
  example U+001C for Left. Use the key code for them.
- **Made events are translated from their key code.** The characters given to
  `keyEventWithType:…` or `CGEventKeyboardSetUnicodeString` are ignored. Consumer tests with a
  letter and a wrong code will fail after the switch; give them the right code or a chosen event.
- **A few layouts have no Latin letters under Command** (`USLinuxKana` gives kana). There is then no
  Command-Z, as in AppKit's own menus built from Latin letters.

### Control shortcuts

There is no second mode. The function ignores Control, so Control-R gives `r` with Kana Typing too, and
Control-`[` gives `[` on the ABC, Russian, Greek and Kana layouts above. A Control shortcut on a letter can use it.

It does not say which control byte a terminal should send. Those differ: on German the key that gives
Escape with Control is `ä` with Command, and on Polish, Croatian and Slovak QWERTY, Y and Z are exchanged. A
caller that wants "Control-[ means Escape" on every layout compares `characters` with U+001B. A
terminal keeps sending `characters`.

## ASCII keys

```odin
ascii_key :: proc(event: rawptr) -> (key: rune, ok: bool)
```

Vim's normal mode, key labels and similar states take a key as a command although Command is not
held. `charactersIgnoringModifiers` is then a kana under Kana Typing, and `command_key` gives the wrong
letter for Dvorak - QWERTY Command. `ascii_key` translates the key code and Shift of the event in
the layout macOS uses for ASCII input (`TISCopyCurrentASCIICapableKeyboardLayoutInputSource`).
With an ASCII layout selected, that is this layout. With Kana Typing it is the ASCII layout used last.

On the main thread, pass a borrowed `NSEvent` of a key down or key up. Command, Control, Option and
Caps Lock are ignored. The result keeps its case, so Shift-G is `G`, and may be a letter such as `ö`.
A dead key gives its own character, such as `^`. The procedure keeps nothing after the call and makes
no Odin allocations.

It returns `0, false` for a missing event, another object, another event type, a missing layout, a
key that gives no single character, and for control and function characters. Use the key code for Return, Escape
and the arrows. The caller then falls back to the plain character. Use `ascii_key` only while a
key is a command. Text that is inserted or searched for keeps the character of the event.

`layout_key` is the same translation for a layout that the caller holds. The tests use it with named
layouts, without selecting them. No test selects Kana Typing: that
the source function returns an ASCII layout there needs a check by hand.

## Gate

`install_gated` adds a per-view gate to the routed adapter. The view owner
sets it before attaching a session and clears it after detachment. The
session copies the gate on attach. Its user data stays alive through the last
`leave`, even if `Route.settled` detaches and destroys the session.

The gate can decline native edits, commands and queries before they reach
the route, and clip the screen rectangle returned for a candidate window.
`enter` runs before the session is pinned and must preserve the binding.
`leave` runs after unpinning and any settlement, without consulting the
session again. `view_document` borrows the bound client's snapshot for
immediate use, including during composition resolution.
