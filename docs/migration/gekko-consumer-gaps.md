# Gekko gaps recorded by Bukko and Emaki

Slice `gekko-consumer-gaps`, base `993411c`. The requests come from section 14 of Bukko's
`bukko-card-actions.md` and section 10 of `bukko-adopt-image-codec.md`. Every claim was checked
against this checkout. All five outcomes are in scope. Section 11 lists what stays open.

## 1. Verified gaps

| # | Claim | Finding |
| --- | --- | --- |
| 1 | `accessibility` cannot be imported next to another Raven | True. `accessibility/press_model_test.odin:9` imports `../vendor/raven/quint-odin`, and Odin compiles the test files of imported packages in a consumer's `odin test`. A consumer with its own copy fails with `Duplicate declaration of 'package quint_odin'` |
| 1 | `window/fixture` has the same problem | False. Its only runner import is in `window/fixture/replay/main.odin:19`, a separate main package. A consumer test imports it and passes |
| 1 | Other packages | None affected. One consumer test importing the 39 other public packages next to a second `quint-odin` builds and passes with `-o:none` and `-o:speed` |
| 2 | Accessibility has no group or static text | True. `Role` (`accessibility/bridge_darwin.odin:14`) has Checkbox, Menu_Item and Button. `Element` has no parent. `element_parent` (`element_darwin.odin:120`) always answers with the view |
| 3 | No policy keeps a layer open and passes the press | True. `Outside` (`popup/owner.odin:11`) has Consume, Pass and Keep. Keep also consumes |
| 4 | No reusable font | True. `line_init` (`text/line.odin:145`) calls `create_font` each time. Measured: 500 prefixes of 60 bytes take 64 ms with `line_init` and 14 ms with one font |
| 4 | No line fitting | True. `text_field/layout.odin:104` (`wrap_row`) is a third private version, inside Gekko |
| 5 | Orientation cannot come from the caller | True. `container.Options.orientation` (`image_codec/container/types.odin:89`) is Apply or Ignore. `session_read` (`decode_darwin.odin:190`) turns an absent tag into 1, so the caller cannot tell the two apart |

Two corrections to the brief:

- `panel_text.odin` is not a binary search. It reads caret positions from one shaped window of at
  most 200 scalars. Only `text_wrapped` and `text_clipped` in `builder.odin` search. The two
  disagree with each other, see section 5.4.
- Bukko's search works on scalars and can cut inside a grapheme cluster. `text.fit` must not, so
  "equal" means equal after flooring to a cluster boundary.

## 2. User journey

1. A Bukko engineer imports `accessibility` in a package that replays its own Quint model.
   `odin test` builds.
2. With VoiceOver, the user reaches the chat popup as a group, reads each turn as text and presses
   its buttons. When the popup closes, the whole group is withdrawn.
3. A passive bar stays on screen while the user drags the canvas beside it. The canvas gets the
   press, the drag and the release.
4. A long chat turn wraps without a pause. An emoji or an accented letter is never split.
5. A photo whose orientation is known only from its container opens upright with no rotation code
   in the application.

## 3. Invariants

- **I1.** No file in a public package, tests included, imports the Raven runner. Only `main`
  packages and `tests/` do.
- **I2.** Existing source that uses named fields compiles unchanged and behaves the same. New enum
  values and struct fields are appended, and their zero value is today's behaviour. Neither
  consumer switches over the extended enums or uses positional literals of these structs (checked
  by search in the current Bukko and Emaki checkouts).
- **I3.** An accessibility publication is all or nothing. A parent is a group earlier in the same
  publication, so there are no cycles and no orphans. At most 64 elements in total.
- **I4.** After a newer publication, `invalidate` or `detach`, an old group has no children, no
  parent and no press. Only Checkbox, Menu_Item and Button can be pressed.
- **I5.** A `Pass_Keep` layer never closes because of an outside press, and never takes one. If any
  other layer refuses or consumes the press, the content does not get it. A release always goes to
  whoever got the press.
- **I6.** `text.fit` returns a cluster boundary greater than 0 for nonempty text. The text up to
  it fits the width, unless it is one cluster that is wider. One more cluster does not fit.
- **I7.** `text.fit` creates no font and keeps nothing allocated.
- **I8.** A given orientation replaces the file's in pixels and in `displayed`. `info.orientation`
  still reports the file.

## 4. Package boundaries

| Package | Change | Imports |
| --- | --- | --- |
| `accessibility/press` (new, `gekko_accessibility_press`) | Press decision and queue, moved from `accessibility/press.odin` | none |
| `accessibility` | Keeps `press.odin` as aliases. New group and text elements | adds `press` |
| `accessibility/replay` (new, `main`) | Replays `tests/accessibility/Press.qnt` | `../press`, `../../vendor/raven/quint-odin` |
| `text` | New `font.odin` and `fit.odin` | unchanged |
| `popup`, `image_codec`, `image_codec/container` | Additive | unchanged |

`accessibility/press` removes a real dependency: a replay program cannot reach private procedures,
and the replay needs neither AppKit nor `window`. No tracked file is deleted or renamed, because the
gate rejects that. `press.odin` and `press_model_test.odin` stay with less content.

## 5. Public API and behaviour

### 5.1 `accessibility/press`

```odin
package gekko_accessibility_press

CAPACITY :: 16
Press :: struct {id: u64, generation: u64}
Queue :: struct {items: [CAPACITY]Press, head: int, count: int}

allowed :: proc(attached, current_identity, enabled: bool, element_generation, current_generation: u64, queued: int) -> bool
enqueue :: proc(queue: ^Queue, event: Press) -> bool
dequeue :: proc(queue: ^Queue) -> (Press, bool)
submit  :: proc(queue: ^Queue, attached, current_identity, enabled: bool, id, element_generation, current_generation: u64) -> bool
```

The bodies move unchanged. `accessibility/press.odin` becomes:

```odin
package accessibility
import "press"
Press :: press.Press
@(private) Press_Queue   :: press.Queue
@(private) press_allowed :: press.allowed
@(private) enqueue_press :: press.enqueue
@(private) dequeue_press :: press.dequeue
@(private) submit_press  :: press.submit
```

`press_test.odin` and the boundary check compile unchanged. The boundary check still finds
`Press_Queue` private.

### 5.2 `accessibility`

```odin
Role :: enum u8 {
 Checkbox, Menu_Item, Button,
 Group, // AXGroup: a popup or section; other elements name it as parent
 Text,  // AXStaticText: read, never pressed; the name is its value
}
Element :: struct {
 ..., // unchanged fields
 parent: u64, // last field. 0: the view. Otherwise the id of a Group earlier in the same slice
}
```

No procedure signature changes.

| Query | Group | Text | Others |
| --- | --- | --- | --- |
| `accessibilityRole` | AXGroup | AXStaticText | as today |
| `accessibilityLabel` | name | nil | as today |
| `accessibilityValue` | nil | name (NSString) | as today |
| `accessibilityChildren` | its elements in publication order, never nil | inherited (nil) | inherited (nil) |
| `accessibilityParent` | parent group, or the view's unignored ancestor | same | same |
| `accessibilityHitTest:` | the last child containing the point (recursive), else itself | inherited | inherited |
| `accessibilityPerformPress` | false | false | as today |
| `isAccessibilitySelectorAllowed:` | NO for `accessibilityPerformPress`, else inherited | same | inherited |

Notes from a probe with AppKit objects in a window that was never shown:

- `NSAccessibilityElement` does not search its children in `accessibilityHitTest:`. A plain group
  hides its buttons from the pointer. `NSView` does call the group's method, so the override fixes it.
- `accessibilityChildrenInNavigationOrder` follows `accessibilityChildren`. It needs no override.
- The label of static text is nil so that it is not read twice.

Validation, before anything native is created:

- Group and Text: `checked` and `selected` must be false. `enabled` is reported as given.
- `parent != 0`: some earlier element in the slice has that id and the role Group. Self, later,
  missing and non-group parents reject the whole publication, and the old snapshot stays.
- An element with id 0 stays valid but cannot be a parent.
- `same_checkbox` also compares `parent`.

The view lists only elements with parent 0, in both `view_children` and `view_navigation`.
`AXLayoutChanged` still carries every element. When a Button in a group becomes selected,
`AXSelectedChildrenChanged` is posted on the group. With parent 0 it is posted where it is today.

Group children are computed on each query from `View_State.items`. A group keeps no references to
its children, so there is no retain cycle. `element_revoke` clears `bridge` and `view`, so a stale
group answers with an empty array and a stale child with a nil parent.

### 5.3 `popup`

```odin
Outside :: enum u8 {Consume, Pass, Keep, Pass_Keep} // Pass_Keep: stay open and pass
```

A press outside a stack is decided from the top down to the layer that contains the point:

- Consume and Pass close as today. `Pass_Keep` stays and does not affect the result.
- Closing a lower layer closes everything above it, including a passive layer. A child never
  outlives its parent.
- Keep stops the walk and blocks. `Reply.target` is that layer, even when a passive layer above it
  is still open.
- If no layer consumed or blocked, the content owns the press.

| Stack, bottom to top | Press outside all | Result |
| --- | --- | --- |
| Pass_Keep | content | nothing closes |
| Pass_Keep, Consume | swallowed | top closes, bottom stays |
| Pass_Keep, Pass | content | top closes, bottom stays |
| Consume, Pass_Keep | swallowed | both close |
| Keep, Pass_Keep | swallowed, target is the bottom | nothing closes |

A press on a lower layer leaves passive layers above it open. Its release may then choose a part:
the test `i == o.depth - 1` in the Up branch becomes "every layer above `i` is Pass_Keep". Without a
passive layer the two are the same. A move outside is not consumed when every layer is Pass or
Pass_Keep.

Keys, wheel, `choose`, `interrupt` and `open` do not change. A passive layer that should not take
keys sets `chord = .Pass, other = .Pass, wheel = .Pass`; Escape and arrows still go to the top layer.

Replace the Down loop with the following. A scratch copy with this loop, the Up and Move changes and
the relaxed random-session rule passed the existing owner tests and the five rows above:

```odin
k := hit_index(o, e.x, e.y)
pass, low, kept := true, o.depth, -1
walk: for i := o.depth - 1; i > k; i -= 1 {
	switch o.layers[i].policy.outside {
	case .Keep:
		kept = i
		break walk
	case .Consume:
		pass, low = false, i
	case .Pass:
		low = i
	case .Pass_Keep:
	}
}
cut(o, low, .Outside, &r.closed)
if kept >= 0 {
	o.press = .Swallow
	r.consumed, r.blocked, r.target = true, true, o.layers[kept].token
	return
}
```

### 5.4 `text`

```odin
// One resolved font for many lines. Keep it at a stable address; release with font_destroy.
Font :: struct {
	allocator: runtime.Allocator,
	family:    string, // owned; what Core Text resolved
	size:      f64,
	ref:       CT.FontRef,
	ready:     bool,
}
font_init      :: proc(font: ^Font, family: string, size_pt: f64, allocator := context.allocator) -> Error
font_destroy   :: proc(font: ^Font) // safe on zero, after failure and twice
// Same result as line_init with the font's family and size. The line keeps its own reference.
line_init_font :: proc(line: ^Line, text: string, font: ^Font, allocator := context.allocator) -> Error
// The metrics of line_init without caret stops.
font_measure   :: proc(font: ^Font, text: string) -> (Metrics, Error)

Fit :: struct {
	end:     int,  // where the line must break; > 0 for nonempty text
	space:   int,  // start of the last white space in text[:end], or -1
	after:   int,  // end of that white space, or -1
	advance: f64,  // measured width of text[:end]
	whole:   bool, // end == len(text)
	over:    bool, // the first cluster alone is wider than the width
}
fit :: proc(text: string, font: ^Font, width: f64, allocator := context.allocator) -> (Fit, Error)
```

`end`, `space` and `after` are cluster boundaries. White space means a cluster that starts with
U+0009, 0020, 1680, 2000 to 2006, 2008 to 200A, 205F or 3000. No-break spaces are excluded. The
caller picks its own word rule from these:

- `text_wrapped`: break at `space` when it is positive, else at `end`.
- `panel_fit`: break at `after` when `space > 0 && space >= end / 2`, else at `end`.

**Why caret positions are not enough.** They come from the whole shaped window. A prefix shaped
alone can have another width. Measured at 13 pt, choosing by caret position alone missed the
measured answer for 4 of 68 widths in Japanese, 20 of 68 in Arabic and 32 of 68 in mixed text, by up
to 9 clusters. So positions only give the first guess, and real measurements decide.

**Algorithm.**

1. Empty text gives `{space = -1, after = -1, whole = true}`. A width that is not finite and
   positive is `Bad_Input`. An unready font is `Not_Ready`.
2. Take a window of `clamp(int(min(width / size * 4, 256)), 16, 256)` scalars, or all the text.
   Shape it with `line_init_font` and read its stops.
3. If the window is cut short, drop its last stop: that cluster may continue. With no stop left
   after 0, make the window 4 times larger and repeat step 2.
4. The guess is the last stop whose distance from the first stop is within the width.
5. Search with `lo` (fits, starts at 0) and `hi` (does not fit, starts past the last stop). Probe
   the guess with `font_measure`, then its neighbour, doubling the step. After the direction changes
   or the step leaves the range, bisect. Stop at `hi - lo == 1`.
6. If the last stop of a shortened window fits, make the window 4 times larger and repeat step 2.
7. `end` is stop `max(lo, 1)`; `over` is `lo == 0`.

A prototype of this ran over 11 texts (Latin, kerned Latin, Japanese, Arabic, emoji, Devanagari,
flags, mixed direction, combining marks, Thai, narrow letters) and 55 widths each:

- All 605 answers satisfied I6.
- They equalled the floored scalar binary search in every text whose prefix widths never shrink.
- Arabic differed 3 times and Devanagari once. There a longer prefix can be narrower, so the search
  itself depends on its probe order. I6 is the contract for such text.
- `panel_fit` without its word rule agreed for Latin, emoji, flags and Thai. It differs where caret
  positions mislead, and for lines longer than its 200 scalar limit.
- Two probes per line on average, at most 8, and at most 2 windows.

**Bounds.** At most `2 * ceil(log2(n + 1)) + 2` probes for `n` clusters in the window. Work depends
on the length of the line, not of the remaining text. Only the examined window is validated, so a
hard break or bad UTF-8 further on is reported by the call that reaches it.

### 5.5 `image_codec`

```odin
Options :: struct {
	...
	orientation:       enum u8 {Apply, Ignore, Given},
	...
	cancel:            Cancel,
	given_orientation: u8, // last field. 1 ..= 8 with .Given, otherwise 0
}
Info :: struct {
	...
	orientation_present: bool, // last field. The file has an orientation tag
}
```

- `.Given` with a value outside 1 to 8, or a nonzero value without `.Given`, is `Invalid_Argument`
  before any native call.
- `displayed` follows the given value: width and height swap for 5 to 8.
- `info.orientation` stays the file's value, 1 when absent. With `orientation_present` a caller can
  refuse an explicit 1 that disagrees.
- An unreadable or out-of-range tag is still `Malformed`, as it is with `.Ignore`.

One private helper in `decode_darwin.odin` decides the orientation for both `session_read` and
`decode_frame`:

```odin
@(private)
applied_orientation :: proc(options: Options, file: u8) -> u8 {
	switch options.orientation {
	case .Apply:  return file
	case .Given:  return options.given_orientation
	case .Ignore:
	}
	return 1
}
```

## 6. Ownership and failure paths

| Case | Result |
| --- | --- |
| Element creation fails part way through a publication | Created elements are revoked and released, the old snapshot stays (as today) |
| A caller keeps a group or child after withdrawal | It answers with no children, no parent and a zero frame, and refuses presses |
| `font_init` fails | The record is zero and nothing is retained |
| The font is destroyed before its lines | Lines keep a Core Foundation reference and stay valid |
| `fit` fails in any step | Zero `Fit`, and every line, string and table is released |
| Allocator failure in `fit` or `line_init_font` | `.Allocation` |
| Invalid orientation options | Zero result, no native object |

## 7. Files

Add:

- `accessibility/press/press.odin`
- `accessibility/replay/main.odin`
- `accessibility/tree_test.odin`
- `text/font.odin`, `text/fit.odin`, `text/fit_test.odin`
- `tests/consumer_gaps/check.py`
- `tests/consumer_gaps/consumer/consumer_test.odin`

Change:

- `accessibility/{press,bridge_darwin,element_darwin,view_darwin}.odin`
- `accessibility/{press_model_test,validation_test}.odin`
- `tests/accessibility/verify_press.sh`
- `popup/{owner.odin,owner.qnt,owner_test.odin,check.py}`, `popup/replay/main.odin`
- `text/line.odin`
- `image_codec/container/types.odin`, `image_codec/decode_darwin.odin`
- `tests/image_codec/decode_test.odin`
- `mise.toml`, `ODIN-PACKAGES.md`, `README.md`

## 8. Proof and model

- **Quint, popup.** `outside` gains 3 (pass and keep). `down` is rewritten as a statement over the
  whole stack, not as a copy of the Odin loop: the blocking layer is the highest Keep above the hit
  layer; closing starts at the lowest Consume or Pass above both; the press passes when every layer
  above the hit is 1 or 3. `up` allows a choice under passive layers. In `pointerDown`, `bad` now
  means: not consumed while a layer other than 3 is still open. New run `passiveRun` and new
  reachability witness `noPassive`.
- **Quint, press.** `Press.qnt` is unchanged. The same 256 traces and four coverage cases run
  through the new replay program.
- **No new Lean.** The accessibility tree is valid by its order rule. The `fit` tests measure the
  contract directly on every answer, and Core Text's widths cannot be proved.

## 9. Acceptance tests

Expected values come from AppKit's role names, hand-written tables and independent measurements,
never from the code under test.

### Consumer (outcome 1)

`tests/consumer_gaps/consumer/consumer_test.odin` imports every public package as `gekko:<path>`
and the runner as `raven:quint-odin`. The check copies `vendor/raven/quint-odin` to a scratch
directory and passes `-collection:gekko=<checkout> -collection:raven=<scratch>`. A probe confirmed
that this layout works. One test uses a runner type and one name each from `accessibility`, `popup`,
`text` and `image_codec`.

The check finds public packages itself: every directory with a non-test `.odin` file whose package
is not `main`, except under `tests/`, `vendor/` and dot directories, any path with a `consumer`
component, and `text/sweep/replay/sut`. That is 40 today plus `accessibility/press`. A difference
from the import list fails with the names. No `.odin` file in those directories may import
`quint-odin`.

### Accessibility (outcome 2), `accessibility/tree_test.odin`

These use an NSWindow created with `defer: true` that is never ordered, and check `isVisible` is
false before and after.

1. `group_tree`: group 10 with text 11 and button 12, nested group 13 with button 14, and button 15
   at the top. The view lists 10 and 15. Group 10 lists 11, 12, 13. Group 13 lists 14. Parents match
   by object identity. Roles are `AXGroup`, `AXStaticText`, `AXButton`. The text has its name as
   value and no label.
2. `group_hit_and_press`: hit tests at the centres of 12 and 14 return those elements, an empty
   part of the group returns the group. Pressing 14 queues `{14, generation}`. Pressing a group or a
   text returns false and queues nothing. The press selector is not allowed for them and is allowed
   for a button.
3. `group_withdrawal`: retain the group and a child, then publish, invalidate and detach in turn.
   After each, the retained objects have no children, a nil parent and refuse the press.
4. `parent_validation`: self, later, missing and button parents, and `checked` or `selected` on a
   group or text, are all refused with the old snapshot intact. A chain of 64 nested elements
   publishes, 65 elements do not. The same generation with a changed parent is refused.
5. `flat_publication_unchanged`: with only the three old roles and no parent, children and
   navigation order equal the publication order.

### Popup (outcome 3), `popup/owner_test.odin`

- `passive_layer_passes`: the five rows of section 5.3, each with press, drag and release.
- `passive_child_allows_choice`: a press and release on a part of the lower layer chooses it, the
  passive layer stays, and with `dismiss` both close.
- `random_sessions_keep_every_owner`: replace the assertion that an open layer always consumes the
  press. New rule: when a press is not consumed, every remaining layer is `Pass_Keep`.

### Text (outcome 4), `text/fit_test.odin`

- `font_matches_line_init`: over the 11 texts, `line_init_font` and `font_measure` equal `line_init`
  exactly in metrics, stops and family. The line still works after `font_destroy`.
- `fit_breaks_where_it_must`: for each text and width, measure every cluster prefix with
  `line_init`, collect all valid answers under I6, and require `end` to be one of them. When there is
  only one, it also equals a test-only copy of `text_wrapped`'s scalar search floored to a cluster.
  At least 400 cases must be of that kind.
- `fit_word_rules`: `text_wrapped`'s and `panel_fit`'s word rules, ported into the test, give the
  same breaks for Latin text at widths 40, 300 and 620.
- `fit_giant_cluster`: `e` followed by 40 combining marks, width 1. `end` is the whole cluster and
  `over` is set.
- `fit_lines_cover_the_text`: repeated calls consume each text exactly, always moving forward.
- `fit_cost`: with `-define:TEXT_COUNT_WORK=true`, wrapping 2000 words creates no font after
  `font_init` and stays within the probe bound. The first line of a 1 MiB text costs the same probes
  and windows as that of a 4 KiB prefix.
- `fit_refuses`: bad width, unready font, invalid UTF-8, a hard break inside the window, and an
  allocator that fails at each step, with no leak.

### Image codec (outcome 5), `tests/image_codec/decode_test.odin`

- `orientation_given`: the eight literal letter tables of `orientation_table`, applied through
  `.Given` to a file with no tag and to a file tagged 6. `displayed` matches and `info.orientation`
  stays 1 or 6. `orientation_present` is false and true. `probe` agrees with `decode`.
- `orientation_given_refused`: 0 and 9 with `.Given`, and 3 with `.Apply` and `.Ignore`, are
  `Invalid_Argument` with no native object acquired.

### Mutation controls

Each runs on a private copy: the unchanged copy passes, then one edit must make the named test fail.

| Control | Edit | Fails |
| --- | --- | --- |
| `runner-in-tests` | put the `quint-odin` import back into `press_model_test.odin` | the consumer build, with `Duplicate declaration of 'package quint_odin'` |
| `flat-children` | the view lists every element | `group_tree` |
| `late-parent` | accept a parent at any position | `parent_validation` |
| `blind-group` | the group's hit test returns itself | `group_hit_and_press` |
| `unmeasured-guess` | `fit` returns the guess | `fit_breaks_where_it_must` |
| `cut-cluster` | keep the last stop of a shortened window | `fit_giant_cluster` |
| `font-per-probe` | create and release a font in `font_measure` | `fit_cost` |
| `given-ignored` | `.Given` returns the file's value | `orientation_given` |
| `passive-closes` (in `popup/check.py`) | `Pass_Keep` sets `low = i` | `passive_layer_passes` |
| `passive-swallows` (in `popup/check.py`) | `Pass_Keep` sets `pass = false` | `passive_layer_passes` |

## 10. The task

```toml
[tasks."verify:consumer-gaps"]
description = "Verify that a consumer with its own Raven can import every public package, accessibility groups and text, line fitting with one font, and a given image orientation, with mutation controls"
depends = ["build:raven"]
run = "python -B tests/consumer_gaps/check.py"
```

Add `"verify:consumer-gaps"` at the end of `[tasks.test] depends`.

In `verify:packages`, add `--portable accessibility/press` to the `darwin_imports.py` line and add:

```sh
production_deps accessibility --require accessibility/press --require window --forbid bridge --forbid ui --forbid text
production_deps accessibility/press --forbid window --forbid gpu --forbid metal --forbid ui
production_deps accessibility/replay --require accessibility/press --forbid window --forbid gpu --forbid metal
```

`tests/consumer_gaps/check.py` follows `tests/draw_helpers/check.py`: evidence in a unique
`.raven/consumer-gaps-check.*`, a private run directory from `scripts/odin_paths.py`, a log per
command, no retries, at most four processes. Steps:

1. Tools, the public package list and the runner import rule.
2. In parallel: the consumer in both modes; the new tests of `accessibility`, `text` and
   `tests/image_codec` in both modes, with `-vet`, one test thread, bad memory failing and exact test
   counts; the whole `text` package with `-o:none`.
3. The eight controls of this check, in parallel.
4. Pinned sources unchanged. The last line is `CONSUMER GAPS CHECK PASS`.

The popup work is covered by `verify:popup`, and the press replay by `verify:accessibility`.

## 11. Left open

- **Section 10, items 2 and 3 of the image codec note**: a platform image from pixels, and pixel
  operations (area average, premultiply, red/blue swap). They are not among this slice's outcomes.
- **Package names.** Odin needs unique package names in a program. Gekko has plain ones such as
  `window`, `layout`, `ui`, `state` and `fixture`. A consumer with the same name gets the same kind
  of error. Renaming could break existing consumers.
- **`text_field.wrap_row`** still builds a font per row and trusts caret positions. Moving it to
  `fit` would change its line breaks, so it needs its own slice.
- **Adoption in Bukko and Emaki.** Bukko can then drop `panel_fit`, the searches in `builder.odin`
  and `orient_raster`.
- **VoiceOver itself** is not run. Only the AppKit objects are checked.

Duplicated code seen: line fitting in Bukko's `builder.odin` and `panel_text.odin` and in Gekko's
`wrap_row`. Emaki's composer has a related `shaped_prefix`, which was not compared in detail.

## 12. Implementation instructions

1. Create `accessibility/press/press.odin` with the four bodies from `accessibility/press.odin`,
   renamed as in 5.1. Replace the old file's content with the aliases.
2. In `press_model_test.odin` keep `press_two_generations` and `press_queue_last_slot`. Remove the
   replay code and the imports of `core:os`, `core:fmt`, `core:strings` and the runner.
3. Create `accessibility/replay/main.odin` from the removed code, on `press.Queue` and
   `press.submit`. Usage is `replay DIR`. Exit 0 only for 256 traces with all four coverage cases,
   printing the existing line `press replay succeeded: 256 traces and all coverage cases`. Exit 1
   on a failed trace or missing coverage, 2 on wrong usage. Parse each trace strictly first, as now.
4. In `verify_press.sh`, replace the last command and the `PRESS_REPLAY_DIR` export: build
   `accessibility/replay` with `-vet` into `$RAVEN_RUN_DIR/press-replay` and run it on the trace
   directory. The task already runs `odin test accessibility` before this script.
5. Write the consumer test and the check's steps 1 and 2 for it. Confirm that `runner-in-tests`
   fails with the expected message before going on.
6. Accessibility: append the enum values and the field. Extend `valid_checkbox` and
   `same_checkbox`. Add `valid_parents(boxes) -> bool` and call it in `publish` before the
   generation check.
7. In `element_darwin.odin` update the role switch, the label and the value, and give
   `element_parent` the group lookup. Add the children, hit test and selector methods for every
   element, and call the superclass for roles that inherit. In `element_press` pass
   `s.box.enabled && pressable(role)`. Keep the text `s.bridge != nil && s.box.selected` as it is:
   `verify:draw-helpers` uses it as a mutation anchor.
8. In `view_darwin.odin` skip elements with a parent in `view_children` and `view_navigation`, and
   post the selection on the group. Leave `foreign_list` and `layout_changed` alone.
9. In `validation_test.odin` change `Role(3)` to `Role(5)`, otherwise that case tests something else.
   Add `tree_test.odin`.
10. Popup: the enum, the Down loop, the Up condition and the Move condition from 5.3. In the replay
    accept `outside` 0 to 3. Update the model as in section 8.
11. In `popup/check.py` set `TEST_COUNT` to 20, add `passiveRun` and `noPassive`, adapt the anchor of
    `lost-draft` to the new loop so that Keep behaves like Consume, add the two passive controls and
    expect 12 controls.
12. Text: move the part of `line_init` after the family name into a private `line_shape` and use it
    from `line_init_font`. Keep the order of checks and allocations in `line_init`, because existing
    allocation-failure tests depend on it. `line_init_font` calls `CF.Retain` on the font.
13. Write `fit.odin` as in 5.4. Count fonts in `create_font`, probes in `font_measure` and windows in
    `fit`, only when `TEXT_COUNT_WORK :: #config(TEXT_COUNT_WORK, false)` is set. Then write
    `fit_test.odin`. Put `fit_cost` inside `when TEXT_COUNT_WORK`. The check builds with the define
    and requires the exact test count, so a missing `fit_cost` fails it.
14. Image codec: the enum value, the two fields, `check_options` and `applied_orientation`. Add the
    two tests. Leave the anchors used by `image_codec/check.py` unchanged.
15. Finish `check.py`, the task, the `[tasks.test]` entry and the `verify:packages` lines. Add a
    short paragraph per package to `ODIN-PACKAGES.md` and one usage example for `fit` and for groups
    to `README.md`.
16. Run `verify:accessibility`, `verify:popup`, `verify:packages`, `verify:consumer-gaps`,
    `test:text`, `verify:image-codec`, `verify:draw-helpers` and `verify:text-field`. The last four
    cover existing users of the changed files. Report each result with its log. If an outcome cannot
    be finished, revert it completely and report it as open.

Baseline before any change: `verify:accessibility`, `verify:popup` and `verify:packages` pass on
`993411c`, together in 104 seconds.

## 13. Implementation status

All five outcomes are implemented. Outcome status:

| # | Outcome | Status |
| --- | --- | --- |
| 1 | A consumer with its own Raven can import every public package (41, `window/fixture` included) | Done |
| 2 | Accessibility group and static text with a parent ID | Done; only the AppKit objects in a never-shown window were checked, not VoiceOver |
| 3 | `popup` `Outside.Pass_Keep` | Done |
| 4 | `text.Font`, `line_init_font`, `font_measure`, `text.fit` | Done; `text_field.wrap_row` is unchanged (section 11) |
| 5 | `image_codec` caller-given orientation | Done |

Differences from the design:

- `accessibility/press.odin` uses private wrapper procedures for the four names, because Odin
  refuses attributes on a procedure alias.
- The popup model has two new runs, `passiveRun` and `passiveKeepRun`: one run would exceed the
  six openings the model allows.
- `fit_breaks_where_it_must` compares with the scalar search where cluster prefix widths never
  shrink.
- The `flat-children` and `late-parent` control edits are written so that they pass `-vet`.

Passed with `mise run`: `verify:consumer-gaps` (8 controls), `verify:accessibility`,
`verify:popup` (20 tests, 12 controls), `verify:packages`, `test:text`, `verify:image-codec`,
`verify:draw-helpers`, `verify:text-field` and `verify:text-emphasis`. Not run: the full
`mise run test`, VoiceOver, and a build of Bukko or Emaki against this checkout.
