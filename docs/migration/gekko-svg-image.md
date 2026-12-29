# SVG with embedded pictures and patterns

Status: implemented. Base `fa9c678`. Packages: `image_codec/svg` and `image_codec/svg/markup`.
It continues [gekko-nested-svg](gekko-nested-svg.md) (called NS here) and replaces the `image` and `pattern` entry of its section 11. Every rule there that is not named here stays.

## 1. Verified gap

Two real files of Matplotlib 3.11.2, `imshow` and hatched bars, give `.Unsupported` with `Reason.Markup` on the base. The nine other kinds that were tried are drawn.

| Where | Rule | What Matplotlib writes |
| --- | --- | --- |
| `image_codec/svg/markup/markup.odin:82-98` | `image` and `pattern` are not in `element_allowed` | both elements |
| `markup.odin:411` | an `href` must be `#name` | `xlink:href="data:image/png;base64,` then a line feed, then one line of base64 |
| `expand.odin:112`, `definition` | a pattern would not survive in `defs` | `<defs><pattern patternUnits="userSpaceOnUse" x="0" y="0" width="72" height="72">` |
| `graph.odin:52`, `gradient` | any other paint is charged as a copy at each reference | five bars with `style="fill: url(#h...)"` |

### What AppKit draws

Measured on macOS 26.5, offscreen, with the native calls of `decode_darwin.odin`. About 120 small drawings were compared with files written without the feature and with
WebKit (a `WKWebView` without a window, fed from memory), which served as the second opinion. "Right" means equal to WebKit within 1 of 255.

| Input | AppKit |
| --- | --- |
| `image`: `x y width height`, one or both sizes missing, `preserveAspectRatio` (`none`, meet, slice, each alignment tried), `transform`, clip of a parent, own clip, `opacity`, nested `svg`, inside a pattern | right |
| PNG with palette, grey, 16 bits, `gAMA`, `sRGB`, `pHYs`; JPEG in RGB and CMYK | right |
| `image` with own clip **and** `transform` | **wrong**: the clip is not moved |
| `image` with `width` in `pt` or `%` | **wrong size** |
| `image` with `width="0"` | **wrong**: drawn at natural size |
| `image` with `display="none"` or `visibility="hidden"` | **wrong**: drawn |
| `image` with `image-rendering: pixelated` | **wrong**: smoothed |
| `image` in a `clipPath` | **wrong**: it clips; SVG does not allow it |
| JPEG with an EXIF orientation | **wrong**: not turned |
| JPEG without its tables | blank, and success |
| `data:image/png` that holds an SVG document | **it runs that document** |
| `pattern` in user space: `x y`, `patternTransform`, `viewBox`, `href`, pattern in pattern, gradient, `use` or picture in it, content larger than the tile; as fill, stroke, inherited, through `style`, on a transformed shape | right. Tile edges at fractions of a pixel are rounded differently |
| `pattern` with `objectBoundingBox`, the **default** | sizes right, **origin wrong**: tiles start at the user origin, not at the shape |
| the same as a stroke | **wrong** |
| `pattern` with `width` in `pt` or `%` in user space | **wrong size** |
| `pattern` with `opacity` | **wrong**: applied; SVG does not apply it |
| `pattern` with `transform` or `display` | differs from WebKit |

Both real files, expanded by a scratch copy of the present writer, are drawn right: see the tolerances in section 8.

### What it costs

Unoptimized harness, 500 x 500, times of a busy machine vary by a factor of three:

| Input | Time |
| --- | --- |
| one rectangle, tile 2 x 2, `rotate(30)`: a file of 321 bytes, 62,500 tiles | 2.2 s |
| the same, tile 10 x 10 with 100 circles | not done after 9 s |
| tile 0.01 x 0.01, not turned | 0.07 s: AppKit keeps a drawn tile |
| 1000 shapes with a 100-circle tile, not turned | 7.5 s: the tile is drawn again for each shape |
| 1000 pictures of 1 x 1 pixel | over 9 s; 200 take 1.5 to 3.7 s |
| 1000 pictures of 256 x 256 | 7.4 s |
| one picture of 4096 x 4096 | 0.8 s |

So turned tiles must be counted as copies, and pictures need a limit on their number as well as on their pixels.

## 2. User journey

A Bukko or Emaki user opens a plot saved by Matplotlib with `imshow` or a hatch. The host calls `svg.decode` with a box on a worker, as now, and gets the picture.
Nothing changes in the host. A file with a damaged, oversized or external picture, or a pattern that refers to itself, gives an error at once; `svg.inspect` names the reason and place.

## 3. Invariants

N1 to N8 of NS stay. N8 now reads: a drawing without `use`, `DOCTYPE`, a rewritten `*` rule, `image` or `pattern` reaches AppKit byte for byte.

- **P1** AppKit receives a picture only if it was strict base64, its bytes are one complete PNG or JPEG of the declared type, and the raster codec decoded it.
- **P2** Before any native call: at most 256 pictures and 8 Mi pixels, counted once per copy that a `use` makes. Their text counts in the 4 MiB of input and, per copy, in the 16 MiB of output.
- **P3** Before any native call: pattern work is at most 100,000. Work is the elements drawn to fill all shapes with tiles (5.4).
- **P4** A pattern that reaches itself through `href`, a paint in its content, or a `use` is refused with `Reason.Cycle`.
- **P5** Each wrong row of section 1 is repaired or refused with a reason. None is drawn as AppKit draws it.
- **P6** An `href` that is neither `#name` nor inline PNG or JPEG on an `image` stays refused. Nothing is fetched.

## 4. Boundaries and API

No package is added, and no import between packages. `markup` stays portable: it already imports `image_codec/container`, which has the raster scan and the PNG stream check.
`image_codec/svg` already imports `image_codec`, whose `decode` is the bounded raster decoder.

```odin
package gekko_svg_markup

MAX_PICTURES        :: 256
MAX_PICTURE_PIXELS  :: 8 << 20
MAX_PATTERN_WORK    :: 100_000

Reason :: enum u8 {
	None, Markup, References, Cycle, Depth, Elements, Bytes, Length, Viewport, Clip, Placement, Stylesheet, // unchanged
	Base64,    // an inline picture is not strict base64
	Picture,   // the content is not one sound PNG or JPEG of the declared type, or its element has a form AppKit draws wrongly
	Pictures,  // too many pictures or pixels
	Rendering, // image-rendering asks for hard pixels
	Pattern,   // a pattern form AppKit draws wrongly and this package does not repair
	Tiles,     // too much pattern work
}

Report :: struct {
	reason: Reason,
	at, references, elements, expanded_elements, expanded_bytes, depth: int, // unchanged
	pictures, picture_pixels, pattern_work: int, // pictures and pixels with copies
}

Picture :: struct {
	bytes:  []u8, // lifetime: a part of Prepared.raster
	format: container.Format,
	width, height: u32,
	at: int,
}

Prepared :: struct {
	bytes, owned: []u8, allocator: runtime.Allocator, // unchanged
	pictures: []Picture, // owned until prepared_destroy; each picture of the file once
	raster:   []u8,      // owned until prepared_destroy
}
```

New members go at the end, so existing values keep their numbers. Procedures and `svg.decode` keep their signatures. Consumers that switch over `Reason` completely must add cases;
none in this repository does. `References`, `Depth`, `Elements`, `Bytes`, `Pictures` and `Tiles` give `.Too_Large`; `Base64` gives `.Malformed`;
`Picture` gives `.Malformed` for damaged content and `.Unsupported` for another format, another type than declared, or an element form; the rest `.Unsupported`.

## 5. Rules

### 5.1 Reader (`markup.odin`)

- `element_allowed` gains `image` and `pattern`.
- On an element named exactly `image`, an `href` may be an inline picture: `inline_picture(value)` accepts `data:image/png;base64,` and `data:image/jpeg;base64,`, prefix in any case, nothing else before the comma.
  It returns the format and the text after the comma. The text is not examined here.
- `Document` counts `pictures`, `patterns` and the capacity `raster += len(text)/4*3`. The input limit keeps the last below 3 MiB.
- `Node` gains `picture` and `pattern` (index or -1) and `plain`. `plain` is false for a node if any ancestor, or the node, is something other than `svg`, `defs` or `g`; or is a `g` or `defs` with an attribute
  other than `id`; or is an `svg` whose `fill`, `stroke` or `style` contains `url(`. A pattern uses the value of its parent.

### 5.2 Pictures (`picture.odin`, new)

Runs after the second read, in document order, before `visit`. For each `image`:

1. The element. In a `clipPath`: `.Clip`. In `text`: `.Placement`. Choose the attribute `href`, else the first that ends in `:href`; another spelling (`HREF`), or a `#name`: `.Picture`. No `href`: draws nothing.
2. `x y width height`: absent or `position()` of `expand.odin`, parsed with `strconv.parse_f64`; a magnitude above 1e6, a negative size, or a size between 0 and 1e-6: `.Length`. A size of exactly zero draws nothing.
   `transform` must pass `transform_ok`. `preserveAspectRatio` is `none`, or `x{Min,Mid,Max}Y{Min,Mid,Max}` with an optional `meet` or `slice`; else `.Picture`.
3. Its `style`, read with the new `style_property(style, name)`: `x y width height transform` give `.Length`. `display: none` and `visibility` other than `visible`, as style or attribute, give `.Picture`.
4. `base64_decode(text, out) -> (n, ok)`. The alphabet is `A-Z a-z 0-9 + /`. Space, tab, CR and LF are skipped anywhere, since Matplotlib and Inkscape write them. The other characters must come in fours, with one or two `=` at the very end only,
   and the unused low bits before `=` must be zero. Empty text is refused. Failure: `.Base64`.
5. `container.scan`. The format is the declared one and `scan.end == len(bytes)`, else `.Picture`.
6. `container.pixels_ok` with `MAX_AXIS`, then `sum_within` of pictures and pixels seen so far, else `.Pictures`. This precedes step 7, so inflating is bounded.
7. For PNG `container.png_stream_check`; `.Out_Of_Memory` passes through, another error is `.Picture`.

Even a picture that draws nothing goes through 4 to 7. If a drawing has pictures, `image-rendering` on any element, as attribute or in `style`, must be `auto`, `smooth`, `optimizeQuality` or `high-quality`, and no style sheet may contain it: `.Rendering`.
It is inherited, so all elements are looked at.

**Written form.** `<image` with its kept attributes, no `href` variant and no `transform`, then ` href="data:image/png;base64,` (or `jpeg`), the characters without white space, `"/>`. Children are dropped.
If there was a `transform`, the whole stands in `<g transform="...">...</g>`; that repairs the clip.

**In `decode`**, after `prepare` and before `NSData`, each `Prepared.pictures` entry goes through
`codec.decode(p.bytes, {formats = {p.format}, size = codec.Fit{1, 1}, trailing = .Reject, animation = .Reject, cancel = options.cancel}, allocator)`, and the result is destroyed at once.
An error is returned as it is. `info.orientation != 1` is `.Unsupported`. These two checks need ImageIO, so `inspect` cannot report them; say so in its comment. Everything else `inspect` and `decode` judge alike.

### 5.3 Graph (`graph.odin`)

- `paint_server(kind)` is `gradient(kind) || kind == "pattern"`. It replaces `gradient` where `visit` and `visit_bucket` set the cost of a target to zero: a pattern is written once and referred to. `paint_only` keeps `gradient`, so a style sheet beside a `use` still cannot name a pattern.
- The states already find P4: content, paints and `href` of a pattern are children and references of its node.
- `Cost` gains `pictures` and `pixels`, added with `sum_within`; above the limit `.Pictures`.
- Levels are 2 for `use`, for `image`, and, if the drawing has a pattern, for a `rect`, `circle` or `ellipse` that has a reference. The latter also cost 256 bytes more, an `image` 64: the group of 5.4 or 5.2.

### 5.4 Patterns (`pattern.odin` and `paint.odin`, new)

**Resolve**, after `visit`, so chains have no cycle and at most 160 steps. For each pattern, once: `x y width height patternUnits patternContentUnits patternTransform viewBox preserveAspectRatio` come from the pattern or the nearest one along `href`;
the content from the first with a child element. `.Pattern` if:

- its parent is not `plain`. Definitions move into a flat `defs` when written, so inherited paint would be lost, and a painted ancestor could reach the pattern itself;
- its identifier is not unique in the drawing, or `href` leads to no pattern;
- it has `transform`, `display` or `visibility`, or a `style` with one of these, `opacity` or `clip-path`;
- a length is not `position()`; with `objectBoundingBox`, `position()` with an optional `%` is right too. A magnitude is above 1e6, or a positive size below 1e-6;
- `viewBox` is not four numbers with positive sizes, `preserveAspectRatio` fails 5.2, or a unit word is unknown;
- `patternTransform` does not parse (below) or has a determinant below 1e-12;
- `patternContentUnits` is `objectBoundingBox` while `patternUnits` is `userSpaceOnUse`.

A missing, zero or negative size draws nothing, in AppKit too. When a pattern is written, `opacity` and `clip-path` are dropped and `href` becomes plain `href`; `definition` includes it, so all rules for definitions apply.

If a drawing has patterns, a style sheet may not contain `transform` or a `url(#name)` that leads to a pattern: `.Stylesheet`. The walk below cannot see either.

**Bounding box units.** Only a `rect`, `circle` or `ellipse` may refer to such a pattern, with its own `fill` (attribute or style), and every reference of that element must be this pattern; its `patternTransform` must be absent. Else `.Pattern`.
Its `stroke` may not name a paint server, its own or an inherited one, also `.Pattern`: AppKit draws box units wrongly as a stroke, and the group below would move an inherited pattern or gradient in user space. The walk below sees the inherited one.
A stylesheet that could supply a paint-server stroke or override geometry on a box-unit shape gives `.Stylesheet`. When a stylesheet declares geometry for user-space patterns, only the canvas bound is used.
`x y`, `cx cy`, `r`, `rx ry` must be `position()`, not negative for radii and sizes, and not in `style`. Such an element is written as

- `rect`: `<g transform="T translate(X Y)"><rect .../></g>` without `x`, `y` and `transform`;
- `circle`, `ellipse`: `<g transform="T translate(CX CY) translate(-RX -RY)">`, with `cx="RX" cy="RY"` inside. `ellipse` needs both radii.

The minus is set in the text: a leading `+` is dropped and a leading `-` removed. No float is printed. The box now starts at the origin, where AppKit is right.

**Work** (`paint.odin`). A recursive walk over the drawing as it will be written: it follows `use`, skips definitions and keeps the state `{linear: [4]f64, fill, stroke: int}`. The graph has bounded its length and depth.

- `linear_parse(text) -> ([4]f64, bool)` reads `matrix translate scale rotate skewX skewY` with their legal numbers of arguments and keeps the linear part; the shift does not matter. In a drawing with patterns, an element whose `transform` does not parse, or stands in `style`, gives `.Length`.
- A nested `svg` or `symbol` with a `viewBox` multiplies by its scale; sizes there must be `position()`, else `.Viewport`.
- `fill` and `stroke` hold a pattern, no paint server, or another paint server. They are inherited. An attribute and a style property that name two patterns: `.Pattern`; if only one names a pattern, that one counts. `inherit` keeps the value, another value clears it.
- At a shape, `text` or `tspan`, each painted pattern `p` is charged, in this order:
  1. **Tile size** `(tw, th)` in the user space of the shape. User space units: `width` and `height` of `p`. Box units: `(fw*bw, fh*bh)`, where `fw`, `fh` are `width` and `height` as fractions (a value with `%` is divided by 100)
     and `(bw, bh)` is the box of the shape: `width height` of a `rect`, `2r 2r` of a `circle`, `2rx 2ry` of an `ellipse`, an absent one being 0.
  2. A pattern that draws nothing (no content; a size missing, zero or negative), or box units with `bw` or `bh` zero: the charge is 0. Nothing is divided before this step.
  3. `N` is the state's linear part times the one of `p`. An entry that is not finite: `.Length`, at the shape. Products of accepted transforms can overflow.
  4. If `N` has no turn or skew (both off-diagonals, or both diagonals, at most 1e-9 of the largest entry) and the shape is in the main drawing, the charge is `elements(p)`. This needs no inverse, so `scale(0)` passes here.
  5. Else `|det N|` must be at least 1e-12, written `!(abs(det) >= 1e-12)` for the refusal so that NaN is refused: `.Length`, at the shape. The test of `patternTransform` alone does not cover this: `matrix(1 1 1 1 0 0)` on the shape or a group makes `N` singular.
  6. The charge is the smaller of the canvas charge and, for the fill of a `rect`, `circle` or `ellipse` with plain lengths, the charge of the shape's own box. One that is above the cap does not count; if none is left: `.Tiles`.
- Canvas charge: `tiles_along(ex, tw) * tiles_along(ey, th) * elements(p)`, where `ex = |i0|*W + |i2|*H` and `ey = |i1|*W + |i3|*H` are the extent of the canvas taken into the tile space by the inverse `i` of `N`.
  The canvas is the `viewBox` of the root; if `width` and `height` have the same unit, the longer side of the wider ratio is extended to what the viewport shows. Without `viewBox`, `width` and `height`; if neither can be read, `.Viewport`.
- Own box charge: the same formula. User space units: `(bw, bh)` through the inverse of `p`'s part, by `tw`, `th`. Box units: `tiles_along(1, fw) * tiles_along(1, fh) * elements(p)`; the size of the shape cancels out.
- `tiles_along(l, t) = floor(l/t) + 2`. With `q = l/t` in `f64`, `!(q <= f64(cap))` counts as above the cap **before** the cast to `int`; the negated form also stops NaN and infinity. The products use `mul_within(a, b, cap)`, which compares `a <= cap/b` first.
- `elements(p)`: shapes, texts and pictures in its content, at least 1, once per pattern. A pattern inside a pattern is charged by tiles even when not turned, with the tile (or the `viewBox`) as canvas. A pattern with bounding box units may not contain a painted pattern: `.Pattern`.
- The sum uses `sum_within`; above `MAX_PATTERN_WORK`: `.Tiles`, at the shape.

### 5.5 Order in `process` (`prepare.odin`)

count; allocate; read again; sort identifiers; **pictures**; `visit`; `validate_rewrite`; **resolve patterns**; **pattern references and work**; write twice. A drawing with an `image` or a `pattern` is always rewritten, so the early return and `rewrite` test both counters.

## 6. Ownership and failure

- `Document` owns `nodes`, `ids`, `refs`, and now `patterns`, `pictures` and `raster`. They are allocated with the exact counts of the first read, so malformed XML still allocates nothing. `destroy_document` frees all.
- On success with `publish`, `pictures` and `raster` move to `Prepared` after the output exists: assign, then clear the fields in `doc`. On any error `Prepared` is empty. `prepared_destroy` frees all three; nil, zero and repeated calls stay harmless.
- `Picture.bytes` points into `raster`, which never grows.
- Base64 is decoded only into `raster`. AppKit receives the text again, not these bytes; both come from the same characters.
- In `decode`, each decoded picture is destroyed in its loop step. `cancel` is polled there by the codec and once after the loop.
- Peak memory: 4 MiB input, 3 MiB raster, 16 MiB output, and one inflated picture's window. No threads, no global state, no new framework binding.

## 7. Proof

`image_codec/svg/markup/Picture.lean` (core Lean, nothing admitted) and `PictureDriver.lean` were compiled for this design with `-DwarningAsError=true` and are in the shared notes. Raven's axiom audit was not run: its CLI was not built in this checkout. The task runs it.

- `mulWithin_eq`, `charge_eq`: a charge is accepted exactly when the true product is within the cap, and then it is exact.
- `tiles_covered`: wherever an extent starts, no more tiles meet it than `tiles_along` charges.
- `decodedSize_encoded`, `decodedSize_le`: the size of strict base64, and the capacity of `raster`.

The driver prints 132 rows: 80 `ROW charge w= h= tw= th= e= | work=` and 52 `ROW base64 chars= pads= | bytes=`; 81 are `none`. `Expansion.lean` still covers the sums.
Not proved: `f64` extents, the reader, the walk, the codecs, AppKit. **No Quint**: one call without interleaving; the visit states are those of NS.

## 8. Acceptance tests

Fixtures in `tests/svg_image/files/`: `matplotlib_imshow.svg` (20 KB), `matplotlib_hatch.svg` (10 KB) and their `.want.png`, copied from `files/` in the shared notes. They are output of Matplotlib 3.11.2 with only the `dc:date` line removed; the
PNG files are Matplotlib's own drawing at 72 dpi. `tests/svg_image/files/README.md` says so and gives the two plot calls. They hold no path or user name.

`image_codec/svg/markup/picture_test.odin` and `pattern_test.odin`, pure. They use only drawings written in the test file and never `#load` from `tests/svg_image/`. Odin compiles the test files of imported packages too, and the copies that
`tests/nested_svg/check.py` makes hold only `image_codec` and `tests/nested_svg`: such a `#load` would break every control of `verify:nested-svg`. Checks on the two fixtures stand in `tests/svg_image/` and use the public `markup` procedures.

| Test | Expects |
| --- | --- |
| `picture_rows_match_lean` | all 132 rows, by key: `mul_within` and `tiles_along` for the charge; `base64_decode` of texts made of `A` and `=` for the size |
| `base64_is_strict` | the vectors of RFC 4648 section 10; white space between and inside groups. Refused: `Zg`, `Zg=`, `Zh==`, `Zm9=`, `Zg==Zg==`, `=`, `Z===`, `-_`, `&#10;`, no text |
| `picture_content` | hand-made 2 x 1 PNG accepted. Refused: PNG declared as JPEG and the reverse, GIF, an SVG document, a wrong CRC, short image data, a byte after the end, each prefix of the bytes |
| `picture_limits` | 256 pictures accepted, 257 not; the same through `use`; pixels at and one row above 8 Mi, by headers with valid CRC and short data, so the reason tells which check came first (`.Picture`, then `.Pictures`) |
| `picture_forms` | one drawing for each refusal in 5.2 with reason and place; external, `file:`, `data:image/svg+xml`, `data:text/html` and `data:` without `;base64` keep `.Markup` |
| `pattern_cycles_are_refused` | fill in own content; `href` to itself; two by `href`; two by fill; through `use`; stroke. `.Cycle`. Without the closing reference: accepted |
| `pattern_work_is_bounded` | the 321-byte drawing of section 1 (tile 2, turned): `.Tiles`. Tile 5: accepted, `pattern_work` 19,044. Not turned: 1. With a turn on the group, the rectangle uses its own-box bound and a path uses the turned canvas bound. Nested: product |
| `box_tiles_are_scaled` | a `rect` with box units, one element in the tile, below `rotate(30)`, canvas 500 x 500. 10 x 10 with `0.5` and with `50%`: 16. 500 x 500 with `0.5`: 16. 10 x 10 with `1%`: 10,404; with `0.1%`: `.Tiles`. A side of 0: 0 |
| `degenerate_transforms` | a user space pattern below `matrix(1 1 1 1 0 0)`: `.Length` at the shape. Below `scale(1e200) scale(1e200) rotate(30)`: `.Length`. Below `scale(0)`: 1. A `rect` of 10 x 10 at 30 degrees with a tile of 1e-6: `.Tiles` |
| `pattern_forms` | one drawing for each refusal in 5.4 |
| `picture_text` | exact output for: a picture with transform and clip, `xlink:href` with a line feed, a `use` of a picture, a pattern in `defs` with a `use` in it, box units on `rect` and `circle` with signs |
| `picture_damage` | two short drawings written by hand, one with a picture, one with a nested pattern: every prefix refused; 5,000 edits with a fixed seed return and leave nothing allocated; each accepted output passes the reader at expanded limits and is within the report |
| `picture_allocation_failures` | `prepare` and `inspect` with an allocator that fails at each allocation in turn |

By hand: `(floor(500*(cos 30 + sin 30)/5) + 2)^2 = 138^2 = 19,044`, for the canvas and for the shape's own box alike when the pattern turns; with tile 2 it is `343^2 = 117,649`, above the limit. With tile 5 and the turn on an ancestor, the pattern still aligns with the rectangle's own box, which gives `102^2 = 10,404`. A path in that group gives 19,044.
Box units: `(floor(1/0.5) + 2)^2 = 16`, `(100 + 2)^2 = 10,404`, `(1000 + 2)^2 = 1,004,004`. For 10 x 10 with `0.5` the canvas alone would give 19,044, and `0.1%` read as `0.1` would give 144, so the rows tell the mistakes apart. The hatch has two elements in a tile and five bars.

`tests/svg_image/`, native, offscreen, except the two `fixture_` tests, which are pure. The fixtures are loaded here with `#load("files/...")`:

| Test | Expects |
| --- | --- |
| `matplotlib_picture` | at 504 x 360 against `want.png`, over all channels: mean difference at most 1.6 and at most 1.6 % above 32. Inside (121,45)-(396,319), only the picture: none above 16, mean at most 0.3 |
| `matplotlib_hatch` | the same for the whole; inside the same rectangle mean at most 0.6 and at most 0.6 % above 32 |
| `picture_pixels` | rows of section 1 against flat rectangles, each channel within 1: plain, all fits, flip as Matplotlib writes it, transform with clip, zero size, opacity, `use`, in a pattern, PNG and JPEG (JPEG within 4) |
| `pattern_pixels` | `x y`, `patternTransform` with scale and quarter turn, `viewBox`, `href`, stroke, inherited, nested, `use` inside, larger content, box units on three shapes with transform and a stroke in a plain colour; against tiles written out in a clip, within 1. Tiles at whole pixels |
| `picture_refusals` | JPEG without tables, JPEG with orientation 6, an SVG document as PNG, an external picture beside a listening socket: an error from `decode`, no connection |
| `fixture_work` | `markup.inspect`: the hatch has `pattern_work` 10 and no picture; the other has one picture and `pattern_work` 0 |
| `fixture_damage` | every prefix of both fixtures, without white space at the end, is refused; 5,000 edits of each through `markup.prepare` return and leave nothing allocated; `markup.check` accepts each accepted output that is within the input limits |
| `picture_drawings_damaged` | 200 edits of each fixture through `decode`: an error or a picture, no leak |

The Matplotlib tolerance covers differences in text and edge rendering. The hand-written PNG cases use solid color for resampling comparisons and matching raster dimensions for sharp internal color boundaries. The ellipse comparison insets the painted blocks from the tile seams so that it checks the shape origin and geometry without AppKit's seam rounding. The channel tolerances are unchanged.

Measured for the design:

| Drawing | whole: mean, above 32 | inside: mean, above 32, largest |
| --- | --- | --- |
| picture, as designed | 0.86, 0.84 % | 0.19, 0 %, 13 |
| WebKit against the same file | 0.86, 0.83 % | |
| picture upside down | 11.96, 12.0 % | 26.4, 26.4 %, 230 |
| picture moved by one unit | 1.09, 0.88 % | 0.35, 0 %, 16: refused by the mean inside |
| hatch, as designed | 1.21, 1.12 % | 0.33, 0.26 %, 163 |
| WebKit against the same file | 1.26, 1.25 % | |
| bars without the hatch | 3.56, 3.2 % | 3.87, 3.5 % |
| hatch moved by three units | 5.84, 5.0 % | 7.12, 6.0 % |

Mutation controls, each on a private copy; the named test must fail with its message:

| Control | Change | Test and message |
| --- | --- | --- |
| `base64` | the unused bits are not compared | `base64_is_strict`: `loose base64 must be refused` |
| `picture-content` | the result of `container.scan` is ignored for the format | `picture_content`: `a picture must be what it declares` |
| `picture-pixels` | the pixel sum is not checked | `picture_limits`: `the pixels of all pictures must be bounded` |
| `picture-count` | the count is not checked | `picture_limits`: `the number of pictures must be bounded` |
| `pattern-cycle` | the two `Active` tests of `graph.odin` are always false | `pattern_cycles_are_refused`: `a pattern cycle must be refused as a cycle` |
| `tile-work` | a turned tile is charged as one that is not | `pattern_work_is_bounded`: `turned tiles must be counted` |
| `box-tiles` | `%` is not divided by 100 | `box_tiles_are_scaled`: `box tiles must be scaled by the shape` |
| `singular` | the determinant of `N` is not checked | `degenerate_transforms`: `a singular transform must be refused` |
| `picture-clip` | `transform` stays on the `image` | `picture_pixels`: `picture and flat drawing differ` |
| `box-origin` | the group with `translate` is left out | `pattern_pixels`: `pattern and flat drawing differ` |
| `native-check` | `decode` skips the raster codec | `picture_refusals`: `an undecodable picture must be refused` |
| `missing-row` | one Lean row removed | `picture_rows_match_lean`: `missing Lean row` |

## 9. Task

```toml
[tasks."verify:svg-image"]
description = "Verify SVG with embedded pictures and patterns: strict base64, raster limits, pattern cycles and work, real Matplotlib files, pixels and mutation controls"
depends = ["build:raven"]
run = "python -B tests/svg_image/check.py"
```

Add it to `[tasks.test].depends` and to `wait_for` of `verify:window-text`, next to `verify:nested-svg` in both.

`tests/svg_image/check.py` follows `tests/nested_svg/check.py`: modes from `check_modes`, children through `shared_build.SLOTS` (at most two), one binary per package and flags, tests selected at run time through `gate_verdicts`, evidence in a
unique `.raven/svg-image-check.*`. In order: prove `Picture.lean`, write exactly 132 rows; the new tests of `markup` and `tests/svg_image` with the same flags; the twelve controls. The rows go in `SVG_PICTURE_ORACLE`.

Each copy for a control holds `image_codec` without `container/*_test.odin`, `tests/svg_image`, and `tests/nested_svg/files`. `markup/damage_test.odin` loads `plot.svg` and `plot_flat.svg` from the last, and the container tests import fixtures of `tests/image_codec`.
Take the `dependency_tests` filter from `tests/nested_svg/check.py`. Measured on the base with test builds of such trees: without `tests/nested_svg/files`, both `markup` and a `tests/svg_image` package that imports `svg` fail to compile; with the container tests, the latter fails as well; with the layout above both compile.

## 10. Implementation instructions

1. Read the safety skill and sections 2 to 6 of its guide. Copy `lean/Picture.lean` and `lean/PictureDriver.lean` from the shared notes to `image_codec/svg/markup/`, and the four files of `files/` to `tests/svg_image/files/`. Write the README there.
2. Write `tests/svg_image/` with `matplotlib_picture` and `matplotlib_hatch` first. Run them once on the unchanged code and record that both fail.
3. `types.odin`: limits, `Reason`, `Report`, `Picture`, `Prepared`, the internal fields.
4. `markup.odin`: 5.1. These texts must stay exactly once, because `tests/rest_gekko/check.py` and `tests/nested_svg/check.py` edit them: `folded_equal(local, "href") && !fragment(value)` (append the exception for pictures after it, so the text stays whole),
   `attr, local, value := attribute(s, &at) or_return`, `if !element_allowed(full)`, `!starts(system_id, 0, "http://www.w3.org/")`; in `graph.odin` the `Active` tests, `if a > cap || b > cap-a` and the three depth tests; in `expand.odin` `if !kept_attr(attr.key, index == 0 && !copying)`;
   in `style.odin` the `STROKE_TYPES` line.
5. `style.odin`: `style_property`, built on `css_delimiter`. `picture.odin`: 5.2 without the writer. Then `graph.odin`: 5.3. Type check; run the picture tests that need no output.
6. `expand.odin`: `write_image`, called from `write_node`, also below `copying`; `definition` with `pattern`; the group for box units. It has 359 lines; stay under 1,000 in every file.
7. `pattern.odin`: `linear_parse`, resolving, box references. `paint.odin`: the walk, with the six steps of a charge in the order of 5.4. The walk must treat `use`, `symbol`, `defs` and definitions exactly as `write_node` does; share `use_target`, `viewport`, `discarded` and `definition` instead of repeating their conditions.
8. `prepare.odin`: 5.5 and section 6. `decode_darwin.odin`: the loop over `prepared.pictures`. Re-export the limits a host may show in `image_codec/svg/types.odin` only if a test needs them.
9. The rest of the tests and `check.py`. Run each control once by hand if its message does not appear.
10. Documents: the SVG paragraph of `README.md` says that embedded images are refused: replace it with the accepted forms and the three new limits. Add pictures and patterns to the `image_codec/svg` paragraph of `ODIN-PACKAGES.md`. Point the first entry of section 11 of `gekko-nested-svg.md` here. Set the status above.
11. Run `verify:svg-image`, `verify:nested-svg`, `verify:rest-gekko`, `verify:packages`, `verify:safety`, `verify:check-modes`, `verify:check-runner`. At most two builds at once, `-o:none` only. Report each result and what did not run.

## 11. Left open

- `image-rendering: pixelated`, which Matplotlib writes for `imshow(interpolation="none")`: refused with `.Rendering`. A repair would enlarge the pixels through the raster codec and embed the result.
- JPEG with an EXIF orientation: refused. A repair would re-encode it.
- JPEG data that is cut inside a scan but ends properly: ImageIO draws what is there, as the raster codec does. Pictures in GIF, WebP, AVIF or SVG: refused.
- Box units as stroke, on paths, text or groups, or with `patternTransform`; a pattern named in a style sheet; a pattern below a `g` with attributes; percent and unit lengths: refused with a reason.
- Turned tiles are charged for the whole canvas when the shape is a path, so a dense turned hatch on many paths may be refused although its real cost is lower. Matplotlib turns no tiles.
- AppKit and the hand-written clipping equivalent can disagree on tile seam pixels in an elliptical fill, even with integer dimensions. The offscreen probe found one such pixel for a 40 × 20 ellipse with color touching a tile edge.
- Unchanged faults of AppKit without a picture or pattern: `display` and `visibility` are ignored, also on a group around a picture; a paint that refers to nothing is black, also with a fallback colour; a clip beside a `transform` on other elements; nested `opacity`.
- `mask`, `filter`, `marker`: refused as before.
- Time is bounded by counts, not by a clock: at the limits several seconds, unoptimized. AppKit cannot be interrupted while it draws. Hosts decode on a worker.

## Gekko gaps

None: the change is inside Gekko and adds no framework binding. Code duplicated between Emaki and Bukko was not looked for in this slice.
