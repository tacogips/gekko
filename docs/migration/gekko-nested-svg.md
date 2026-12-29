# SVG pictures with nested references

Status: implemented. Base `f9c8869`. Packages: `image_codec/svg` and `image_codec/svg/markup`.
It replaces the `use`, `DOCTYPE` and work rules of section 5.5 of [rest-gekko](rest-gekko.md); every other rule there stays.

## 1. Verified gap

`svg.decode` refuses every SVG file that Matplotlib writes. There are two refusals, both `.Unsupported`:

| Where | Rule | What Matplotlib writes |
| --- | --- | --- |
| `image_codec/svg/markup/markup.odin:273` | any `<!` that is not a comment | `<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">` |
| `markup.odin:325-328` | a `use` on or below any element with an `id`, or more than 256 `use` | every tick marker and glyph is a `use` inside `<g id="figure_1"><g id="axes_1">...` |

The second rule does not look at references at all. It was a cheap way to keep the expansion linear.

**Relaxing the rules is not enough.** AppKit's own `use` is wrong in ways that give a silent bad picture.
Measured on macOS 26.5 with the calls of `decode_darwin.odin` (`NSImage`, `drawInRect:`), against files without references:

| Input | AppKit draws |
| --- | --- |
| `use` of a `g`, `symbol` or `use` that holds a `use` | nothing, and reports success |
| `use` with `x`, `y` or `transform`, target with its own `transform` | the target's transform is lost. Matplotlib glyphs carry `transform="scale(0.015625)"`, so the second glyph of every label is a block 64 times too large |
| `use` with `x` and `transform` | wrong position and size |
| `use` with `fill`, `style` or `opacity` that the target also has | the value of the `use` wins; SVG says the target's |
| `use` with `width` of a `rect` | the rectangle changes size |
| `use` with `clip-path`, target with another | one clip is lost |
| two elements with one `id` | the last one; SVG says the first |
| `g` inside `clipPath` | the clip is ignored |
| `clip-path` on an element that also has `transform` | the clip is not moved by that transform |
| `*{stroke-linejoin: round; stroke-linecap: butt}`, in every Matplotlib file | `*` rules are ignored, so lines get mitred joins; type selectors and lists of them work |
| nested `svg` with `width`, `height` and `viewBox` | right, and clipped. Without a size: wrong |
| elements nested 160 deep, thread with a 512 KiB stack | right. 400 deep: no image |

So Gekko must resolve references itself and hand AppKit a drawing without them.

Cost, measured with unoptimized harness and a 40 x 20 target: 10,000 small shapes 0.8 to 1.1 s; 131,072 shapes 3.2 s;
a 24 KB path drawn 125 times (3 MB) 1.8 s, 250 times (6 MB) 4.2 s, 2000 times (48 MB) not done after 25 s.
The last one is a 0.1 MB file. The present rules accept 256 uses of a path of up to 4 MB, so today's work is not bounded usefully.

## 2. User journey

A Bukko or Emaki user opens a plot saved by Matplotlib. The host passes the bytes to `svg.decode` with a box, on a worker, as
now. Ticks, labels and markers are drawn where a browser draws them. A file that refers to itself, or that unfolds to too much
work, gives an error at once; the host can call `svg.inspect` and show why.

## 3. Invariants

- **N1** AppKit never receives a `use` element or a `DOCTYPE`.
- **N2** A drawing with references gives the pixels of the same drawing written without them.
- **N3** Before any output is allocated and before any native call: expanded elements at most 100,000, expanded bytes at most
  16 MiB, expanded depth at most 160, references at most 100,000. All four are counted and reported.
- **N4** The analysis takes time linear in the elements and references, plus sorted lookups. It never unfolds to count.
- **N5** A reference cycle is refused with `Reason.Cycle`, through `use`, `clip-path`, paint and gradient `href` alike.
- **N6** References outside the document stay refused. The `DOCTYPE` identifiers are compared and dropped, never fetched or passed on.
- **N7** Any input returns an error or a picture: no crash, no leak, no partial result.
- **N8** A drawing without `use`, `DOCTYPE` and rewritten `*` rule reaches AppKit byte for byte as before.

## 4. Boundaries and API

No package is added. `markup` stays portable (imports `image_codec/container` and `core:` only) and gains the graph and the
writer: both need its tokenizer, and it is the only consumer of the result. `image_codec/svg` stays the only AppKit user.

```odin
package gekko_svg_markup

MAX_BYTES             :: 4 << 20   // unchanged
MAX_EXPANDED_ELEMENTS :: 100_000
MAX_EXPANDED_BYTES    :: 16 << 20
MAX_EXPANDED_DEPTH    :: 160
MAX_REFERENCES        :: 100_000

Reason :: enum u8 {
	None,
	Markup,       // refused by the reader: grammar, element, attribute, external reference or a limit of 5.1
	References,   // too many references
	Cycle,        // an element refers to itself, directly or through others
	Depth,        // too deep once references are followed
	Elements,     // too many elements once references are followed
	Bytes,        // too much markup once references are followed
	Length,       // a position or transform of a `use` that is not plain numbers
	Viewport,     // a symbol or svg with a viewBox, used without width and height
	Clip,         // a clipPath with a `use` that is not a plain shape
	Placement,    // a `use` inside text
	Stylesheet,   // a CSS rule that copies would not follow
}

Report :: struct {
	reason:            Reason,
	at:                int, // byte offset of the refused element; 0 with .None and .Markup
	references:        int,
	elements:          int, // as written
	expanded_elements: int, // with every reference followed
	expanded_bytes:    int,
	depth:             int, // expanded
}

Prepared :: struct {
	bytes:     []u8, // lifetime: borrows `encoded`, or is `owned`
	owned:     []u8, // nil when nothing was rewritten
	allocator: runtime.Allocator,
}

check            :: proc(encoded: []u8, allocator := context.allocator) -> container.Error // inspect without the report
inspect          :: proc(encoded: []u8, allocator := context.allocator) -> (report: Report, err: container.Error)
prepare          :: proc(encoded: []u8, allocator := context.allocator) -> (prepared: Prepared, report: Report, err: container.Error)
prepared_destroy :: proc(prepared: ^Prepared) // nil, zero and repeated calls are harmless
```

`check` keeps its name and result but is no longer `contextless`. Its only production caller is `decode_darwin.odin:68`.

```odin
package gekko_image_svg

Report  :: markup.Report
Reason  :: markup.Reason
inspect :: markup.inspect // why a drawing is refused, and what it unfolds to; no AppKit call
decode  :: proc(...)      // signature unchanged
```

`codec.Error` gains no member, because consumers switch over it. The mapping: `References`, `Depth`, `Elements` and `Bytes`
give `.Too_Large`; the other reasons give `.Unsupported`; `.Markup` carries the reader's own error. `.Out_Of_Memory` has `Reason.None`.

## 5. Rules

### 5.1 Reader (`markup.odin`)

Unchanged, except:

- **`DOCTYPE`.** At most one, after the XML declaration and before the root; space and comments may surround it. Exactly
  `<!DOCTYPE` space `svg` space `PUBLIC` space, a quoted public identifier that starts with `-//W3C//DTD SVG `, space, a quoted
  system identifier that starts with `http://www.w3.org/`, optional space, `>`. Neither literal may hold `<`, `>`, `&` or `[`.
  Anything else, an internal subset `[` included, is `.Unsupported`; end of input inside it is `.Truncated`. `<!DOCTYPE svg>` stays refused.
- The two `use` rules go, with `inside_id` and `uses`.
- The reader is called twice. The first call checks everything and counts elements, identifiers, references and `use`; it allocates
  nothing, so malformed input never allocates. The second fills arrays of exactly those sizes.

A reference is an `href` (by local name, as now) or each `url(#name)` in an attribute. An identifier is any attribute with the
local name `id`; an element may have several. If a `use` has both `href` and a prefixed one, `href` counts.

### 5.2 Graph (`graph.odin`)

Nodes are in document order: `first`, `tag_end`, `last` (byte offsets), `next` (index after the subtree), kind, reference range,
state, and the memo `elements`, `bytes`, `height`. Identifiers are sorted by `(name, node)` and found by binary search.

- A `use` refers to the **first** element with that name. Every other reference counts **all** elements with that name, since AppKit takes the last.
- A missing target is no error: it draws nothing.

`visit(node, depth)` is recursive; it refuses at depth 160, so the stack is bounded. States are `New`, `Active`, `Done`.

1. `Active`: `.Cycle`, at the element that holds the reference. `Done`: refuse with `.Depth` if `depth + height - 1` is over the limit, else return the memo.
2. If `depth > MAX_EXPANDED_DEPTH`: `.Depth`. This comes second, so a cycle shorter than the limit is reported as a cycle; a longer one is `.Depth`.
3. Own cost: elements 1, or 2 for a `use` (it becomes two groups). Bytes: the span of the element minus the spans of its
   children, plus 64 for a `use`, plus 64 for each `*` in a `style` text.
4. Add the cost of each child and each target with `sum_within(a, b, cap) -> (int, bool)`, which compares `b <= cap - a` before it adds.
   A target that is a gradient is visited, for cycles, but adds nothing: it is paint, not another drawing.
5. `height` is the own levels (2 for a `use`) plus the largest height below.

`visit(root, 1)` reaches every element, because definitions are children too. They are counted once more than drawn, so the bound
stays above the output. A document with neither references nor a rewrite borrows its input without allocating. A stylesheet-only
rewrite reserves 64 bytes per rewritten selector in the report and skips the graph.

### 5.3 Writer (`expand.odin`)

It runs if there is a `use` or a `*` rule to rewrite (5.4). Otherwise `bytes` is the input, or the input from `<svg` on if there was a `DOCTYPE`.
The writer runs twice over one procedure: once counting, then into a buffer of exactly that length. Both stop with `.Bytes` above the limit.
It writes elements anew from their attributes:

- No comments, and no text except inside `text` and `style`.
- Drop attributes with a prefix, `xmlns:*` included, except `xml:space`. A gradient's reference is written as plain `href`
  (AppKit follows it). Keep `xmlns` on the root only. Other values are copied raw, with their own quotes.
- Drop `title`, `desc`, `metadata` and all prefixed elements.
- `defs` and `symbol`, where they stand: a `defs` element with only the `clipPath`, gradient and `style` elements found anywhere below.
- **`use`** that draws: `<g transform="T translate(X Y)">` if it has `transform`, `x` or `y`, then `<g ...>` with its remaining
  attributes except `href`, `width` and `height`, then a copy of the target, then the closing tags. Two groups, because AppKit does
  not move a clip by the transform of the same element.
- **A copy** is the element with its attributes and content. In a copy, `clipPath`, gradients, `style`, `defs` and `symbol` below the
  target are left out: the originals serve all copies. Identifiers stay, so that `#name{}` rules match; no `use` is left that could be confused by them.
- Target `symbol` without `viewBox`: a `g`. Target `symbol` or `svg` with `viewBox`: `<svg>` with the width and height of the `use`, or
  the target's own where the `use` has none; without both, `.Viewport`. Target `use`: this rule again. Target `clipPath`, gradient, `stop`, `style`,
  `defs`, `tspan` or a dropped element: nothing.
- **`use` in a `clipPath`**: the target must be `path rect circle ellipse line polyline polygon`, else `.Clip`. Write that shape with
  `transform="T translate(X Y) S"`, `S` its own transform, and with the `clip-rule` of the `use` if it has none. A `use` there with
  `clip-path`, or a `style` that contains `clip`, is `.Clip`. A missing target writes nothing.
- A `use` below `text`: `.Placement`.
- `X` and `Y`: trimmed; sign, digits, point, exponent, at most 32 bytes, an optional `px` that is dropped; absent is `0`. No float
  is parsed or printed. `T` and `S`, wherever they are joined, hold only letters, digits, space, `( ) + - . ,`. A `use` with `x` or `y`
  whose `style` contains `transform` is `.Length`. Percent and other units are `.Length`.

The writer descends to at most the depth already accepted by the graph.

### 5.4 Style sheets (`style.odin`)

A small reader over `style` text that `safe_value` has accepted: `selectors { declarations }`, repeated.

- If the drawing has a `use`, each selector must be one type name or `*`, `.name` and `#name` parts, without space, `>`, `+`,
  `~`, `[` or `:` between. The types `g`, `use`, `svg` and `symbol` are refused, since copies add and rename them. Each `url(#name)` must
  lead only to gradients or nothing. Otherwise `.Stylesheet`.
- A selector that is exactly `*`, in a rule where every property starts with `stroke`, is written as
  `path,line,polyline,polygon,rect,circle,ellipse,text,tspan`. These properties are inherited, so this has the meaning of `*`.
  Other `*` rules are copied and AppKit ignores them, as before.
- Without a `use`, text this reader cannot follow is copied unchanged and is no error.

### 5.5 Effects on files that were accepted before

Intended, and to be named in the handoff: the wrong pictures of section 1 become right. Now refused: more than 16 MiB or 100,000 elements when
unfolded; cyclic gradients and clips; a `use` with percent or unit positions; a `use` of a `viewBox` without a size; a `use` of a group in a
`clipPath`; combinators, `:` selectors and rules for `g`, `use`, `svg`, `symbol` beside a `use`; a style sheet clip beside a `use`.

## 6. Ownership and failure

- `inspect` and `prepare` own their arrays and free them on every path. Names are slices of `encoded` and never leave the call.
- `prepare` publishes `owned` once, complete; on any error it returns an empty `Prepared`. No named result is freed or assigned in a `defer`.
- `decode` calls `prepare` where it called `check`, checks the error, then `defer markup.prepared_destroy(&prepared)`. `NSData` copies the bytes,
  so they may be freed at any time after it. Add one poll of `cancel` right after `prepare`.
- Working memory: at most 20,000 nodes and identifiers bounded by the input, 100,000 references, and one output of at most 16 MiB.
- The `nil_allocator` case of `svg_pixels` must still give `.Too_Large`: that drawing has no references, so nothing is allocated early.
- No threads and no global state are added.

## 7. Proof

`image_codec/svg/markup/Expansion.lean` (core Lean, nothing admitted) unfolds a drawing into a forest and covers the bounded sum:

- `checked_iff`: the sum is accepted exactly when the true cost is within the cap, and then it is exact. `refused_iff`: a refusal means above the cap.
- `sumWithin_eq`: no accepted step forms a value above the cap, so `int` cannot overflow.
- `doubling_grows`: `n` levels cost at least `2^n`, so some cap is necessary.
- `document_exact`: the test document with `n` levels has `18 * 2^n - 5n - 12` elements.

`ExpansionDriver.lean` prints `ROW doubling n=.. | elements=..` for n 0 to 15: 6, 19, 50, 117, 256, 539, 1110, 2257, 4556, 9159, 18370, 36797, 73656,
then `none` three times. Both files were compiled for this design with `-DwarningAsError=true`.

Not proved: the memo table equals the unfolding (tested on random drawings), the reader, the writer, AppKit. **No Quint**: one call, no
interleaving; the three visit states are covered by the cycle tests.

## 8. Acceptance tests

Expectations are written by hand, or come from the generator's own flat drawing, or from Lean. Pixel comparison: same size, each
channel within 1, and at least one opaque pixel in the expected picture, so that two empty pictures never pass.

`image_codec/svg/markup/expand_test.odin`, pure:

| Test | Expects |
| --- | --- |
| `cycles_are_refused` | `use` of itself; of its parent; two groups; three; `clipPath` to `use` to `clip-path`; `clip-path` to itself; two gradients: `.Unsupported`, `.Cycle`. A cycle of 200 groups: refused. The same shapes without the closing reference: accepted |
| `budget_matches_lean` | each Lean row: `expanded_elements` equal, or `.Too_Large` with `.Elements`. All 16 rows seen, by key |
| `budget_limits` | bytes: a path used so often that the sum is one step below, then above, 16 MiB; `.Bytes`. Depth: chains just inside and outside 160; `.Depth`. 100,001 references: `.References`. 19,000 plain `use` are accepted |
| `rewritten_text` | exact output for: a group with two uses, a `use` of a `use`, `x` and `transform` together, a `symbol`, a clip, `px`, a missing target, a duplicate identifier, prefixed attributes |
| `refused_forms` | one drawing per remaining reason, with `at` on the right `<` |
| `doctype_rules` | the 1.0 and 1.1 forms accepted and absent from the output; an internal subset, `SYSTEM`, a `file:` and another host, two of them, one after the root: refused |
| `output_is_closed` | for all accepted drawings here and 2,000 random ones: the output has no `use` or document type, passes the reader at expanded limits, and fits the reported byte, element and depth bounds. Also run `check` when the output fits the original input limits |
| `damaged_input` | every prefix of both fixtures is refused. 20,000 edits with a fixed seed (change, delete, repeat a range, swap two names): each returns, nothing stays allocated |
| `allocation_failures` | `inspect` and `prepare` with an allocator that fails at the first, second and each later allocation: `.Out_Of_Memory`, nothing live |

`tests/nested_svg/`, native, with files under `tests/nested_svg/files/`:

| Test | Expects |
| --- | --- |
| `matplotlib_pixels` | `plot.svg`, authored after Matplotlib's structure (declaration, `DOCTYPE`, metadata, `*` rule, groups with `id`, markers and ticks through `xlink:href` with `x` and `y`, a label of three glyphs with `scale(0.015625)` in `defs`, a clip path defined at the end, a marker cut by it, a thick line with corners) equals `plot_flat.svg`, written without `use`, `DOCTYPE` and `style`, with explicit joins |
| `nested_pixels` | one pair per row of the first six rows of section 1, a `symbol` with `viewBox`, a target defined later, a clip through `use`, a clip on a `use` with `x`; three levels deep. Each equals its flat partner. The `fill` row uses `fill` and `style`; for `opacity` the partner is written with a group, see section 11 |
| `random_drawings` | 200 drawings with a fixed seed: the generator writes the nested form and the flat form together; pixels equal |
| `damaged_drawings` | 300 random edits through `decode`: an error or a picture, no leak |
| `refusals_reach_the_caller` | a cycle, the 13-level drawing and an external reference give their error from `decode` and the reason from `inspect`; an existing drawing without references decodes as before |

Random references outside the document in the edits must never succeed; `svg_fetches_nothing` keeps its listener test.

Mutation controls, each on a private copy; the named test must fail with its own message:

| Control | Change | Test and message |
| --- | --- | --- |
| `cycle` | the `Active` test is always false (the depth limit then ends the walk) | `cycles_are_refused`: `a cycle must be refused as a cycle` |
| `budget` | `sum_within` always accepts | `budget_matches_lean`: `the element budget must match Lean` |
| `depth` | the depth tests are always false | `budget_limits`: `expanded depth must be bounded` |
| `target-transform` | a copy drops the target's own `transform` | `nested_pixels`: `nested and flat pictures differ` |
| `star-rule` | the `*` selector is copied unchanged | `matplotlib_pixels`: `plot and flat plot differ` |
| `doctype-host` | the system identifier is not compared | `doctype_rules`: `a foreign document type must be refused` |
| `missing-row` | one Lean row removed from the oracle file | `budget_matches_lean`: `missing Lean row` |

## 9. Task

```toml
[tasks."verify:nested-svg"]
description = "Verify nested SVG references: expansion budget, cycles, Matplotlib structure, flat pictures, damaged input and mutation controls"
depends = ["build:raven"]
run = "python -B tests/nested_svg/check.py"
```

Add it to `[tasks.test].depends` and to `wait_for` of `verify:window-text`, which lists every other check.

`tests/nested_svg/check.py` follows `tests/rest_gekko/check.py`: modes from `check_modes`, at most two children through `shared_build.SLOTS`,
one binary per package and flags through `shared_build.Builds`, tests selected at run time through `gate_verdicts`, evidence in a unique
`.raven/nested-svg-check.*`. In order: prove and publish `Expansion.lean`, write the rows; the three test packages (`markup`, `image_codec/svg`,
`tests/nested_svg`) with `-vet`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`; the seven controls. Copies hold only `image_codec`
and `tests/nested_svg`. The oracle path goes in `SVG_EXPANSION_ORACLE`; without it `budget_matches_lean` fails.

## 10. Implementation instructions

1. Read the safety skill, sections 2 to 6 of its guide, and `markup.odin`. Copy `Expansion.lean` and `ExpansionDriver.lean` from the shared notes
   to `image_codec/svg/markup/`. The two Matplotlib-like drawings there are a start for the fixtures, but the flat one still needs explicit joins.
2. Add `Reason`, `Report`, `Prepared`, the limits and the internal `Document` in a new `image_codec/svg/markup/types.odin`.
3. In `markup.odin`, turn the loop of `check` into a private reader that takes `^Document`, counting or filling (5.1). Add `doctype`. Remove `inside_id`
   and `uses`. Keep these three texts exactly once, because `tests/rest_gekko/check.py` edits them: `folded_equal(local, "href") && !fragment(value)`,
   `attr, local, value := attribute(s, &at) or_return`, `if !element_allowed(full)`. Record an `href` only if `fragment(value)`.
4. Write `graph.odin` (5.2), then `inspect` and `check`. Run the type check, then `cycles_are_refused`, `budget_*`.
5. Write `style.odin` (5.4) and `expand.odin` (5.3), then `prepare` and `prepared_destroy`. `inspect` must report the refusals of 5.3 and 5.4 too: it
   runs the counting pass of the writer, so that `inspect` and `decode` never disagree.
6. In `decode_darwin.odin`, use `prepare` (section 6). Re-export `inspect`, `Report` and `Reason` in `types.odin`.
7. In `markup_test.odin`, the row with 257 `use` elements is now accepted. All other rows keep their result; if one changes, the code is wrong, not the row.
8. Write the tests, the fixtures and `check.py`. Author the fixtures by hand; put no generated Matplotlib file, machine path or user name in them.
   First run the native tests against the old `decode` once and record that `matplotlib_pixels` and `nested_pixels` fail.
9. Update `mise.toml` (section 9), the SVG paragraph of `README.md` (references, the four limits, `inspect`), the `image_codec/svg` paragraph of
   `ODIN-PACKAGES.md`, and the `DOCTYPE` and `use` rows in section 5.5 of `rest-gekko.md`, which should point here.
10. Run `verify:nested-svg`, `verify:rest-gekko`, `verify:packages`, `verify:safety`, `verify:check-modes` and `verify:check-runner`. Report each result, and
    what did not run. Keep every production file under 1,000 lines.

## 11. Left open

- Inline PNG and JPEG pictures and supported pattern paints are covered by
  [SVG with embedded pictures and patterns](gekko-svg-image.md).
- `mask`, `filter` and `marker` remain unsupported.
- Percent and unit positions on a `use`, a `viewBox` target without a size, combinators in style sheets beside a `use`: refused with a reason.
- `*` rules with properties other than `stroke*`: ignored by AppKit, as before.
- AppKit's own faults without any reference include same-element presentation attribute and inline style precedence, `clip-path` beside `transform` on one element, and `opacity` on a group and on the shape in it (measured: 0.5 and 0.5 do not give 0.25): not repaired. Such a drawing looks like its flat form.
- A `symbol` without `viewBox` is not clipped to the size of the `use`.
- Time is bounded by counts, not by a clock. A path that covers itself thousands of times can still take around ten seconds at 16 MiB (extrapolated
  from the 6 MB measurement). Hosts decode on a worker.
- No file from a real Matplotlib run was tried: it is not installed here. The fixtures follow its structure.

## Gekko gaps

None: the change is inside Gekko and adds no framework binding. No code duplicated between Emaki and Bukko was looked for in this slice.
