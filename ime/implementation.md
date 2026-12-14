# Implementation record: AppKit text input adapter (`ime/`)

## Files

| File | Role |
| --- | --- |
| `session.odin` | Portable session: snapshots, range resolution, mark/insert/unmark/cancel, command routing, queries, rect and hit validation. No Apple imports. |
| `convert.odin` | Exact UTF-16 → UTF-8 (lone surrogates rejected, NUL/U+FFFD kept, checked bound) and a UTF-8 → UTF-16 oracle. |
| `appkit.odin` | `install`, `install_new_class`, `attach`, `detach`, `bound_session`, `ns_to_utf8`, and the typed `proc "c"` entry points for the 11 `NSTextInputClient` selectors plus `keyDown:`, `cancelOperation:`, `acceptsFirstResponder`. |
| `session_test.odin` | Pure tests: Japanese preedit, unmark/cancel, cat/dog fixture, empty mark/commit, retargeting, same-text reselection, emoji/combining/NUL/U+FFFD, invalid ranges, malformed input, allocation-failure injection, re-entrancy, commands, rects, hits, conversion. |
| `appkit_test.odin` | One native test: registers a private `NSView` subclass, two windowless views, typed protocol messages, `keyDown:` through an overridden `interpretKeyEvents:`, attach/detach rules, collisions, 50 attach/update/destroy cycles. |
| `composition.qnt` | Bounded Quint model (`safe` invariant). |
| `replay/main.odin` | Replay runner mirroring `ui/replay` (selector `op`, exit 0/1/2/3, tracking allocator). |
| `Range.lean` | Standalone Lean proofs; no `sorry`, no axioms. |

## Behaviour implemented from the design

- Installation on a fresh unregistered pair: pointer ivar `^v` (size 8, log2 alignment 3),
  protocol added unless already conformed, all methods via `class_addMethod`; any failure is
  reported (`Install_Error`) and `install_new_class` disposes the pair so nothing partial is
  registered. A pre-existing local method yields `Method_Failed`; a registered class or a
  second install yields `Ivar_Failed`.
- Attach is one to one (`Session_Bound`, `View_Bound`, `Not_Installed`, `Not_Ready`). Detach
  clears the slot and backlink first and is refused with `Busy` during change delivery or key
  dispatch. Destroy refuses a bound, busy or pinned session and is idempotent.
- `keyDown:` calls `interpretKeyEvents:` once with a singleton `NSArray`; recursion and
  dispatch with the mutation guard held are rejected. The binding is pinned for the call.
- Strings: `NSString` and `NSAttributedString` subclasses via `isKindOfClass:`; nil and other
  objects give `Bad_Input`; UTF-16 length is checked against `MAX_TEXT_BYTES` before
  allocation; units are read with `getCharacters:range:`.
- Ranges: only exactly `NSNotFound` (signed maximum) is missing; the unsigned maximum is out of
  bounds. `location ≤ U` then `length ≤ U - location` before any sum; both endpoints must be
  scalar starts (`text.scalar_for_unit`), so an emoji interior is rejected.
- Edits stage fresh storage, publish, notify with borrowed old/new views, then free superseded
  storage. Failures free staging only and leave bytes, selection, mark and rollback untouched.
  Cancel restores the whole series by move; empty marked text ends the composition.
- Queries return NSNotFound/zero rect/nil on failure; out pointers are initialized to missing
  first. Returned `NSAttributedString` objects are autoreleased.

## Decisions and deviations

- Added `session_select` (idle-only host selection, no notification) and `session_saved`
  (read-only rollback projection). The model's `select` operation and the replay need them.
- `command(s, sel, is_cancel)` is one proc used by both `doCommandBySelector:` and
  `cancelOperation:`; while composing a cancel selector cancels and never reaches the host.
- Hook `command` receives the selector as `rawptr`; `selector_name` converts it.
- The `libobjc` calls (`class_addIvar`, `class_getInstanceVariable`, `ivar_getOffset`,
  `class_getInstanceSize`, `class_addProtocol`, `class_conformsToProtocol`, `objc_getProtocol`,
  `object_getClass`, `sel_getName`, `sel_registerName`) now use the toolchain's
  `core:sys/darwin/ObjectiveC` declarations (`ObjC.*`). The private `foreign import` was removed,
  so `ime` no longer exports raw C symbols.
- `BOOL` is Odin `bool` (arm64). Visual caret stops are left to the host layout.
- `mise.toml` has a `test:ime` task (added by the coordinator, outside `ime/`). The native
  test uses one view class per process. Run it single-threaded with
  `odin test ime -vet -define:ODIN_TEST_THREADS=1 -out:.raven/ime-test`. The `ODIN_TEST_THREADS=1`
  environment variable has no effect. Recommend adding the `-define` to `mise.toml`'s
  `test:ime` odin command.

## Verification

Run `mise run test:ime`. The [test record](tests.md) documents coverage
and the limits of direct selector dispatch.

## Corrective pass 1 (review findings 1–2 of round 1)

- `command`, `first_rect` and `index_for_point` now return `false`, `MISSING` and
  `NOT_FOUND` when `s.busy > 0`, before calling any hook. A re-entered cancel while
  composing still routes through `cancel`, which refuses with `.Busy` in `s.last`.
- Native `insertText:` and `setMarkedText:` call `native_edit_ready` before any
  `NSString` conversion or allocation. They record `.Not_Ready` or `.Busy` in `s.last`
  and return. An outer operation overwrites `s.last` with its own result when it ends.
- `keyDown:` checks `s.inited` and a nil `arrayWithObject:` result before dispatch.
- New test `test_reentrant_queries_and_commands_are_refused` re-enters from the
  `command`, `caret`, `hit` and `changed` hooks. It checks that no inner hook ran,
  `s.busy` returned to 0, and the outer result was kept.
- The public API is unchanged. That pass did not address round-1 findings 3–6.

The coordinator then fixed the compile error in the new test and confirmed 26 passing tests.

## Corrective pass 2 (review round 2, findings 2–6)

- **2, test coverage.** `test_reentrant_queries_and_commands_are_refused` resets every probe
  field after each scenario, asserts the probe ran, and captures `s.last` immediately after
  the re-entered `command(..., true)` (must be `Busy`). `appkit_test.odin` gains a native
  re-entrancy section: from inside the `changed`, `command`, `caret` and `hit` hooks, while
  composing, it sends `setMarkedText:` and `insertText:` (valid and `nil`, which must report
  `Busy` rather than `Bad_Input`), `unmarkText`, `doCommandBySelector:`, `cancelOperation:`,
  `firstRectForCharacterRange:` and `characterIndexForPoint:`. It checks no edit was notified,
  text and hook counters did not change, and the composition then cancels cleanly.
- **3, hygiene.** Raw `libobjc` declarations replaced by `ObjC.*` (see above). Internal
  session helpers (`from_text_error`, `snapshot_free`, `boundary_ok`, `snapshot_make`,
  `units_range`, `stage_splice`, `view_of`) are
  `@(private = "package")`. The editor host uses the public read-only helpers `resolve_range` and `resolve_target` to capture the exact replacement span before dispatch.
- **4, Quint.** The five hoisted `nondet` bindings in `step` moved into the branch actions
  that use them (`markStep`, `commitStep`, `selectStep`, `invalidStep`). The reachable
  states and the `op`/`arg` wire values are unchanged.
- **5, proofs and tests.** `Range.lean` adds `RangeArg`, `resolveIdx`, `target`, `relSel`
  with `resolveIdx_sound`, `resolveIdx_guard_fails`, `target_bounded`, `relSel_bounded`
  and concrete examples. `appkit_test.odin` adds native empty, embedded NUL, literal U+FFFD
  and attributed lone-surrogate cases. `boundary_test.odin`'s `agree` now compares the
  rollback selection in UTF-16 units on every step, and the U+FFFD/U+FFFF expectation uses
  explicit byte escapes.
- **6, docs.** This file and `tests.md` corrected (heading, `-define:ODIN_TEST_THREADS=1`,
  counts).

See [verification](tests.md) for the test commands and results.

## Proof boundary

`Range.lean` proves the mathematical range guarantees over the scalar-width model. It does not
prove Odin decoding, table construction, ABI behaviour, allocation or Odin/model correspondence;
those rest on the tests and the seeded replay. Depth-four TLC would check only a bounded prefix.
