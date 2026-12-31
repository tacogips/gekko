# Command keys on every keyboard layout

Base `3453d2c3`. The public procedure `ime.command_key` returns the character that a key gives
with Command held. Gekko's text field and close-request example use it. Emaki and Bukko will
adopt it after updating their Gekko pins.

## Gap

`text_field/field.odin:1100` reads `charactersIgnoringModifiers` and passes it to
`ime.edit_shortcut`. AppKit documents that property as the characters without any modifier except
Shift, so Command is left out as well. With Kana Typing, Command-Z therefore arrives as `つ` (U+3064) and undo,
redo, copy, cut, paste and select all do nothing. The same holds for Russian, Greek, Arabic and
Hebrew. On "Dvorak - QWERTY Command" the shortcuts sit on the wrong keys.

Measured with real key events (`keys-kana.log`, `keys-abc.log` in the notes of this slice):
Command-Z, V, Q, S, 1 and 2 give `つ ひ た と ぬ ふ` in `charactersIgnoringModifiers` and `z v q s 1 2`
in `charactersByApplyingModifiers:` with Command.

### Every place that decides about a Command key

| Place | Now | Change |
| --- | --- | --- |
| `text_field/field.odin:1100` | Plain character | `ime.command_key` |
| `ime/selectors.odin:102` | Comment asks for `charactersIgnoringModifiers` | Comment asks for `command_key` |
| `tests/close_request/consumer/main.odin:79-87` (example editor) | Key codes 13 and 12: physical W and Q on every layout | `ime.command_key`, `'w'` and `'q'` |
| `docs/migration/gekko-text-field.md:146`, `:615` | Same old advice, listed as a gap | Corrected |
| `ime/appkit.odin:653` `imp_equivalent` | Forwards the event, reads no character | None |
| `text_panes` | Routes the event to the focused pane, reads no character | None |
| `native_menu/menu_darwin.odin:324`, `status_item/native.odin:679`, `dialogs/native.odin:188` | Set `keyEquivalent`; AppKit matches it | None |
| `window/classes.odin:593` `deliver_key` | Hands out key code, flags and the event | Comment on `Key` only |
| `window/demo`, `tests/draw_helpers/consumer`, `tests/utility_panel` | Escape, M and A by key code, without Command | None |

The answer keys S, D and Escape of the example editor (`main.odin:91-98`) are used without Command
and stay key codes. No place in Gekko reads the plain character for typing or for Vim commands.

## User journey

Someone types Japanese with Kana Typing in the library search field. Command-A, Command-C, Command-V
and Command-Z work as with the ABC layout, and Shift-Command-Z repeats. Kana still arrive through the
input method. A Russian or Greek typist gets the same. On "Dvorak - QWERTY Command", Command with
the key in the QWERTY V position pastes, although the same key types `k`.

## API

New file `ime/command_key.odin`, `#+build darwin`, package `gekko_ime`:

```odin
// The character the active layout gives for this key with Command held, in lower case.
// See "Command keys" in ime/design.md.
command_key :: proc(event: rawptr) -> (key: rune, ok: bool)
```

`ime` is the package: it already reads `NSEvent` (`key_state_of`) and owns `edit_shortcut`.
`text_field` may not import `window`, and `window` may not import `ime`. `window.Key.event` and the
`event` of the `ime` hooks both convert to `rawptr`. No existing signature changes.

### Body (compiled and tested in a scratch copy)

```odin
#+build darwin
package gekko_ime

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import "core:unicode"

@(private = "file")
SHIFT :: NS.UInteger(1) << 17
@(private = "file")
COMMAND :: NS.UInteger(1) << 20

command_key :: proc(event: rawptr) -> (key: rune, ok: bool) {
	if event == nil do return
	o := (^NS.Object)(event)
	if !intrinsics.objc_send(bool, o, "isKindOfClass:", intrinsics.objc_find_class("NSEvent")) do return
	// AppKit raises for any other type.
	type := intrinsics.objc_send(NS.UInteger, o, "type")
	if type != NS_KEY_DOWN && type != NS_KEY_UP do return
	NS.scoped_autoreleasepool()
	flags := intrinsics.objc_send(NS.UInteger, o, "modifierFlags")
	chars := intrinsics.objc_send(^NS.String, o, "charactersByApplyingModifiers:", COMMAND | flags & SHIFT)
	if chars == nil || chars->length() != 1 do return
	unit := chars->characterAtIndex(0)
	if unit >= 0xD800 && unit <= 0xDFFF do return
	return unicode.to_lower(rune(unit)), true
}
```

`NS_KEY_UP :: NS.UInteger(11)` goes beside `NS_KEY_DOWN` in `ime/appkit.odin`.

### Why `charactersByApplyingModifiers:`

`NSEvent.h` says that it translates `keyCode` again with the given modifiers and the current input
source's layout, ignores the event's own modifiers, and leaves the dead key state alone. That is the
question a shortcut asks. `characters` also gives `z` for a plain Command-Z, but Control turns it into a
control byte, Option into a symbol (`Ω` on ABC), and Caps Lock can take part.

## Rules

1. A result is one UTF-16 unit that is not a surrogate, in lower case. Otherwise `ok` is false and
   `key` is 0: nil, not an `NSEvent`, not key down or key up, nil string, length other than one
   (unknown key, dead key, `ab`, `😀`), a lone surrogate.
2. Only Command and the event's Shift are applied. Control, Option, Caps Lock and Function never
   change the answer. The caller reads all modifiers from the flags, including whether Command is
   held at all.
3. Case conversion covers all letters. Latin American gives `Ñ` with Shift-Command and the caller gets `ñ`.
4. No Odin allocation. AppKit's temporary string is released before the return.
5. Never a guess from the physical key when the layout gives nothing.
6. Main thread only, like the rest of `ime`. A call from another thread did not return while the main
   thread was blocked.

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

## Ownership and failure

The event is borrowed for the call. Nothing is kept. There is no error to report: a missing value
means "not a shortcut", and the event goes on to the superclass as today. In `route_equivalent` the
order stays: host hook, Command flag, character, `permit`, command.

## Proofs and models

None. The function has no state and no arithmetic; its content is AppKit's answer. Tests with real
AppKit and layout data cover it. The existing slot model does not change.

## Files

| File | Change |
| --- | --- |
| `ime/command_key.odin` | New, above |
| `ime/appkit.odin` | `NS_KEY_UP` |
| `ime/selectors.odin` | Comment of `edit_shortcut` |
| `text_field/field.odin` | Use `command_key`; drop the unused `NS` import |
| `tests/close_request/consumer/main.odin` | Command-W and Command-Q by character |
| `tests/close_request/check.py` | Add `"ime", "text"` to `MUTATION_TREE` |
| `tests/command_keys/events/events.odin` | New test support: chosen events and layout access |
| `tests/command_keys/command_key_test.odin` | New tests |
| `tests/command_keys/check_key_reads.py` | New source rule |
| `tests/command_keys/check.py` | New task driver |
| `tests/text_field/rig_test.odin`, `field_test.odin` | Chosen events, one new test |
| `text_field/check.py` | Add `"tests/command_keys/events"` to `MUTATION_TREE` and `PINNED_DIRS` |
| `tests/check_modes/check.py` | Add the driver to `GATES` |
| `mise.toml`, `check-runner.toml` | New task, rule in `verify:packages` |
| `ime/design.md`, `ODIN-PACKAGES.md`, `window/keys.odin`, `window/types.odin`, `docs/migration/gekko-text-field.md` | Documentation |

## Tests

Working versions are in the notes folder of this slice under `prototype/`: the procedure, the tests,
`edits.patch` for existing files and the source rule. They passed in the scratch copy.

**Chosen events.** `events.odin` registers a subclass of `NSEvent` that answers `type`,
`modifierFlags`, `keyCode`, `isARepeat`, `charactersIgnoringModifiers` and
`charactersByApplyingModifiers:` from a struct, and records the modifiers it was asked for. With a
layout set, it answers through `UCKeyTranslate` on that layout's data. The layout comes from
`TISCreateInputSourceList` including sources that are not enabled. Nothing selects an input source.

| Test | Expected, and why |
| --- | --- |
| `no_value` | Rule 1, each case. Includes real mouse and flags-changed events, for which AppKit raises an exception if asked. Unknown key code 200 on a real key event. |
| `chosen_characters` | `つ`/`z` gives `z`; `っ`/`Z` with Shift gives `z`; `k`/`v` gives `v`; `Ñ` gives `ñ`; Control, Option, Caps Lock and Function are never asked for. Key down and key up. Runs with allocators that panic. |
| `layouts` | The table above, written by hand from the printed layouts. The plain column is checked first, so a wrong layout cannot pass. Letters again with Shift, all with Control. |
| `appkit_uses_the_command_plane` | Real AppKit events for the 26 letter positions, made with `?` as their characters, equal `UCKeyTranslate` with Command on the current layout. Independent of which layout that is. |
| `shortcuts_read_the_command_character` (`tests/text_field`) | Through `performKeyEquivalent:`: kana undo, redo and paste edit the field. Plain `v` with Command character `k` does not paste. Fails on the base. |

The existing helper `equivalent` in `rig_test.odin` uses chosen events as well. Otherwise the text
field tests would depend on the layout of the person at the Mac.

### Mutation controls

Exact single edits in `ime/command_key.odin`, each in a private copy. All were run in the scratch copy.

| Control | Edit | Test and message |
| --- | --- | --- |
| `plain-character` | The `chars :=` line becomes `_ = flags` and a read of `"charactersIgnoringModifiers"` | `shortcuts_read_the_command_character`: `kana undo is handled` |
| `lost-shift` | `COMMAND \| flags & SHIFT)` to `COMMAND \| flags & 0)` | `chosen_characters`: `asked 100000` |
| `all-modifiers` | `COMMAND \| flags & SHIFT)` to `COMMAND \| flags)` | `chosen_characters`: `asked 140000` |
| `half-a-character` | `if unit >= 0xD800 && unit <= 0xDFFF do return` to `if unit > 0xFFFE do return` | `no_value` |

Removing the type check ends the process with an AppKit exception. That was confirmed by hand and is
not a control, because the controls require a test summary.

## Source rule

`tests/command_keys/check_key_reads.py [ROOT]` runs in the existing task `verify:packages`. It
refuses a read of `charactersIgnoringModifiers` (the exact selector string or the method call) in every
Odin file outside `vendor`, hidden folders and `*_test.odin`, unless the same or the previous line has
`// plain key: <reason>`. A script cannot tell a Command decision from typing, so the rule makes the
author state the reason and the review judges it. The long `keyEventWithType:…` selector is no
read. A selector put together from pieces gets past the rule.

On the base it reports exactly `text_field/field.odin:1100`. After the change the one marked line is in
`events.odin`.

## Task

```toml
[tasks."verify:command-keys"]
description = "Verify the Command character of key events on several layouts, its use by the text field, the source rule and mutation controls"
depends = ["build:raven"]
run = "python -B tests/command_keys/check.py"
```

Add `"verify:command-keys"` to `depends` of `[tasks.test]`. In `verify:packages`, after the
`darwin_imports.py` line:

```sh
python -B tests/command_keys/check_key_reads.py .
```

In `check-runner.toml`:

```toml
[tasks."verify:command-keys"]
always = "Compares AppKit with the keyboard layout in use"
# The source rule scans the whole tree.
reads = ["."]
```

## Instructions

1. Add `ime/command_key.odin` and `NS_KEY_UP`. Change the `edit_shortcut` comment to: "chars is the
   character of command_key. Command must be held; Option or Control gives false."
2. In `route_equivalent`, replace the pool, the read and the nil check by the lines below. Import
   `core:unicode/utf8` and remove the `NS` import.

   ```odin
   key, found := ime.command_key(event)
   if !found {
   	return false
   }
   bytes, n := utf8.encode_rune(key)
   c, ok := ime.edit_shortcut(string(bytes[:n]), ...) // flags as before
   ```

3. In the example editor import `../../../ime`, remove `KEY_W` and `KEY_Q`, and switch on
   `key, _ := ime.command_key(k.event)`. Extend `MUTATION_TREE` in its check.
4. Copy the test support and tests from the prototype and apply the test part of `edits.patch`. Give
   each assertion of `no_value` a message naming its case, so that a control can require it. Add
   `// lifetime:` comments where an event borrows its `Answers`.
5. Write `check_key_reads.py` from the prototype. Exit 0 with the file count, 1 with `file:line` for
   every refused read, 2 for a tree without Odin files.
6. Write `tests/command_keys/check.py` after `tests/ime_answers/check.py` (evidence folder, private
   scratch, `shared_build.Builds`, `gate_verdicts`, `check_runner.parallel`, manifest):
   - Build `tests/command_keys` (all tests) and `tests/text_field` (`key_equivalents_use_the_shortcuts`,
     `key_equivalents_obey_permit`, `shortcuts_read_the_command_character`) once for each
     `check_modes.modes()`, with `ODIN_TEST_INLINE=true` and `ODIN_TEST_THREADS=1`. The text field also
     needs `TEXT_FIELD_COUNT_WORK=true`.
   - Always test the source rule in a temporary tree: a string read, a method read and a comment with
     an empty reason are refused with the right line; a marked read, a line comment, a
     `*_test.odin` file and the long constructor selector pass; an empty tree is an error. Then run the
     rule on the checkout.
   - Run the four controls through `fault_controls.gate("verify:command-keys", ...)`.
   - No formal calls: there is no model here.
7. Add the driver to `GATES`, the task, the `[tasks.test]` entry, the `verify:packages` line and the
   runner entry. Extend `MUTATION_TREE` and `PINNED_DIRS` in `text_field/check.py`.
8. Documentation. `ime/design.md` gets a section "Command keys" after "Routing": the signature, the rules,
   "What callers must know" and "Control shortcuts" from this file, and one example for a `window.Key`
   hook. `ODIN-PACKAGES.md` gets two sentences: `ime.command_key` is the only source for Command
   decisions, and plain reads need the marker. The comments of `window/keys.odin` and `window.Key` point
   to it. Correct the two places in `gekko-text-field.md`.
9. Run the type check after each edit. Then `verify:command-keys` once with `ODIN_CHECK_CONTROLS=1`,
   `verify:text-field` and `verify:close-request`, and the gate tasks. Also run the new task and
   `verify:text-field` through `scripts/check_runner.py`: its sandbox has not been tried with the
   keyboard layout calls. Leave the complete `mise run check` to the merge.

## Gekko gaps

- None blocks this slice. Emaki and Bukko still read `charactersIgnoringModifiers` themselves. A look
  at one checkout of each found these candidates; whether each is a Command decision has to be judged there:
  - Emaki: `strip_window/native.odin` (`layout_shortcut`), `workspace_host/text_selectors.odin`,
    `rich_editor/window.odin`, `rich_editor/window_chrome.odin`, `mac/native.odin`, `terminal/app/native.odin`,
    `document_host/native/client.odin`. Vim and hop input keep the plain character.
  - Bukko: `library_window/import.odin`, `split_window/route.odin`, `text_vim/route.odin`.
- Duplicated between the two: reading one unit of an `NSString` from an event and lowering its case.

## Left open

- `edit_shortcut` keeps its string argument, so consumers compile unchanged.
- Shortcuts that differ only by shifted punctuation need a list of accepted characters in the host.
- `layout_shortcut` in Emaki has a Control mode that accepts `[`. It can call `command_key` and keep its own
  list of accepted characters.
- The real Kana Typing evidence is the log of this slice. The automatic tests use the Kana layout's data,
  because they must not switch the input source.
