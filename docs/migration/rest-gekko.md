# Four remaining requests from Bukko

Slice `rest-gekko`, base `79bb829`. The parts are a prewarmed file dialog, more image formats, font
weights and rounded quads. Each claim was checked against this checkout. "Measured" means a throwaway
Objective-C probe on macOS 26.5 through public calls, with no window or dialog shown. Probe results
are observations of that system, not promises by Apple. The tests in section 9 turn them into checks.

## 1. Verified gaps

| # | Request | Finding |
| --- | --- | --- |
| 1 | Prewarm the file dialog | Missing. `begin` builds the panel itself (`setup` in `dialogs/file_sheet/file_sheet.odin`, `n_panel_new` in `native.odin`). Measured: 1.4 to 1.6 s for the first `openPanel` of a process, 0.25 to 0.36 s for each later one. Every call returns another object, so a warm-up that throws its panel away still leaves about 0.3 s |
| 2a | BMP | Missing. `Format` (`image_codec/container/types.odin`) has PNG, JPEG, WebP, GIF, TIFF. ImageIO decodes BMP |
| 2b | AVIF | Missing. ImageIO decodes it as `public.avif` |
| 2c | SVG | ImageIO does **not** decode it: `CGImageSourceCopyTypeIdentifiers` lacks `public.svg-image`, and a source has no type and no images. AppKit does: `NSImage.imageTypes` lists it and `initWithData:` returns a representation that draws. That is a public call, so SVG is in scope, in its own package |
| 3 | Font weight | Missing. `create_font` (`text/line.odin:109`) takes family and size. `Label`, `Key`, `key_hash`, `key_equal` (`scene_paint/paint.odin`) and `Layout_Spec` (`text_field/layout.odin:14`) have no weight. `Emphasis.Bold` draws synthetic ink and never changes an advance |
| 4 | Rounded quads | **Available today, but neither tested nor documented as one recipe.** See section 6. No new API |

Facts that decide the image design:

- **ImageIO reports success for truncated BMP and AVIF.** Both status calls return 0 and an image of
  full size comes back. A cut BMP gives wrong or empty pixels. A cut AVIF draws nothing at all.
- An AVIF whose `ispe` size was changed to 4096 also "succeeds" and draws nothing.
- In 400 single-bit changes per AVIF, ImageIO rejected some, decoded some, and for the rest returned
  an image that wrote no pixel. It was always all pixels or none.
- `PixelWidth` and `PixelHeight` of an AVIF are the size after `clap` and before `irot`. `irot` 1, 2, 3
  is reported as orientation 8, 3, 6. The pixels are returned unrotated, as for the other formats.
- The system encoder writes 65 x 33 as a 66 x 34 coded picture with a `clap` box. From 3000 x 2000
  on it writes a grid of `av01` tiles, with the grid item in `idat`.
- Major brand `avis` is typed `public.avis`, `mif1` is typed `public.heif`.

## 2. User journey

1. Bukko starts. When the library has been idle for a moment it calls `file_sheet.prewarm`. Nothing
   appears and no focus moves. The user's first Import attaches the sheet without the long pause.
2. The user imports a BMP scan or an AVIF photo. It opens upright. A half-downloaded file is refused
   with a reason instead of opening as an empty picture.
3. The user imports an SVG drawing. It is drawn at the size the page needs. A drawing that refers to
   anything outside itself is refused, and nothing is fetched.
4. A heading in semibold is measured, wrapped and drawn with the same face. If the family has no
   semibold, the nearest weight of the same family is used everywhere.
5. A card with rounded corners lies above the row background and below its title, in one pass.

## 3. Invariants

- **I1.** Existing source compiles unchanged and behaves the same. New parameters come last and have
  defaults. New fields and enum values are appended, and their zero value is today's behaviour. In
  particular an empty `Options.formats` still means the five old formats.
- **I2.** `prewarm` never shows, orders, activates or attaches anything. It creates no application
  object. At most one prewarmed panel exists. One panel serves at most one sheet.
- **I3.** Off the main thread `prewarm` and `discard_prewarmed` touch nothing.
- **I4.** No codec sees BMP, AVIF or SVG bytes before the framing, the axes and the pixel count were
  accepted. For AVIF that includes the size every AV1 item declares in its own sequence header.
- **I5.** An AVIF whose pixels were not all written is `.Malformed`, never an empty picture.
- **I6.** SVG markup that names anything outside the document never reaches AppKit.
- **I7.** For one family, size and weight, `line_init`, `line_init_font`, `font_measure`, `fit` and the
  rasterizer use the same face. `.Regular` takes exactly today's path.
- **I8.** Two labels that differ only in weight never share a sprite.

## 4. Part 1: prewarm

Added to `dialogs/file_sheet/file_sheet.odin`:

```odin
// Builds the system file dialog now, so that the next begin does not wait for it. Shows
// nothing and takes no focus. Blocks the main thread while it builds (over a second for the
// first dialog of a process), so call it while the application rests. ok also when a dialog
// is already waiting. Refused with .Unavailable off the main thread or before the shared
// application exists, .Busy while another call is building, .Allocation if AppKit returned none.
prewarm :: proc() -> (reason: Reason, ok: bool)

// Releases a dialog that prewarm built and no begin used. Harmless without one and off the main thread.
discard_prewarmed :: proc()
```

`reason` is meaningful only when `ok` is false, as in `begin`.

Ownership: `@(private) g_prewarm: struct {panel: rawptr, building: bool}`, touched only on the main
thread. The panel is retained (+1) by `n_panel_new`.

- Order of `prewarm`: thread, application, `building`, panel already there (ok), build in an
  autorelease pool, store.
- `building` is true around `panel_new`, because AppKit may run callbacks while it talks to its
  dialog service. A nested `prewarm` returns `.Busy`. A nested `begin` finds no stored panel and
  builds its own.
- `setup` replaces `n.panel = p.panel_new()` with `n.panel = take_panel()`, which moves the stored
  panel out and clears the slot, or calls `panel_new`. From there every path is unchanged, so
  `release_panel` still runs once per panel on success, failure and revocation.
- A used panel is never stored again. `n_panel_setup` sets title, message, prompt and filter only
  when given, so a reused panel would show the previous request's texts.
- `prewarm` sets no option and creates no request. `st.Table` and its Lean and Quint models do not change.
- `Presenter_Impl` gets `app_ready: proc() -> bool`, in production `existing_app() != nil`.

While it waits, the panel is an invisible window in `NSApp.windows`. A host that counts that list must
look at visibility. Gekko's own code does not count it.

## 5. Part 2: images

### 5.1 Formats

`container.Format` gets `BMP, AVIF` at the end. They bring `bit_set[Format;u8]` to eight values, including `.Unknown`.

```odin
ALL_FORMATS     :: Formats{.PNG, .JPEG, .WebP, .GIF, .TIFF}   // unchanged: what an empty set selects
KNOWN_FORMATS   :: ALL_FORMATS + {.BMP, .AVIF}                // everything decode can read
```

A caller opts in with `formats = {.PNG, .BMP, .AVIF}` or `KNOWN_FORMATS`. Re-export `KNOWN_FORMATS` from
`image_codec/types.odin`. The one consumer switch over `Format` that was found (Bukko) is
`#partial`. `encode` keeps refusing everything but PNG and JPEG.

`Scan` gets `coded: u64` at the end: the sum of the pixels of all AV1 items, 0 for other formats.
`check_bytes` refuses `scan.coded > 4 * limits.pixels` with `.Too_Large`, beside the existing
`pixels_ok`. Four covers colour, alpha, a thumbnail and tile padding.

`type_name` gains `com.microsoft.bmp` and `public.avif`. All other steps of `decode` stay as they are.

### 5.2 `scan_bmp` (new file `container/scan_bmp.odin`)

Signature `BM`. All integers little endian. In this order:

1. Fewer than 18 bytes: `.Truncated`. Header size not in {40, 52, 56, 108, 124}: `.Unsupported`
   (this includes the 12-byte OS/2 header). Header incomplete: `.Truncated`.
2. Width is an `i32` above 0. Height is an `i32`, not 0 and not `min(i32)`; negative means top row
   first, and `Scan.height` is its magnitude. Planes is 1. Otherwise `.Malformed`.
3. Compression 0 with 1, 4, 8, 16, 24 or 32 bits, or 3 (bit fields) with 16 or 32 bits. Compression
   1, 2, 4, 5, 6 and all others: `.Unsupported`. Another depth: `.Malformed`.
4. Colours: for up to 8 bits, `biClrUsed` or `1 << bpp` when 0; more than `1 << bpp` is `.Malformed`.
   For higher depths, `biClrUsed` entries, at most 256.
5. The pixel offset is at least 14 + header + 12 for bit fields after a 40-byte header + 4 x colours,
   else `.Malformed`.
6. `stride = bmp_stride(width, bpp)`. `range_ok(len, offset, stride * height)`, else `.Truncated`. Use
   `u64`: both factors are below 2^33 and 2^31, so the product fits.
7. `end = offset + stride * height`. The file-size field is not trusted and not checked.

`bmp_stride :: proc "contextless" (w: u32, bpp: u32) -> u64` = `(u64(w) * u64(bpp) + 31) / 32 * 4`, in `plan.odin`.

Measured pixels: 32-bit without masks and with three masks is opaque, the fourth byte is ignored. A
124-byte header with an alpha mask gives premultiplied alpha.

### 5.3 `scan_avif` (new file `container/scan_avif.odin`)

Contextless, no allocation, every read guarded by `range_ok`. The file starts with an `ftyp` box.
`scan` recognises `ftyp` at offset 4 before it gives up, with `.Partial` handled as for RIFF.

1. Major brand `avif`, else `.Unsupported` (HEIC, `avis`, `mif1` and MP4 end here).
2. Walk the top-level boxes: 32-bit size, size 1 with a 64-bit size, size 0 up to the end of the file.
   A box size below its header is `.Malformed`. A box past the end is `.Truncated`. `moov` is
   `.Unsupported` (image sequence). Exactly one `meta`: none is `.Truncated`, two are `.Malformed`.
3. Inside `meta` a child past its parent is `.Malformed`. Required once each: `pitm`, `iinf`, `iloc`,
   `iprp` with `ipco` and `ipma`. Optional: `iref`, `idat`. Unknown boxes are skipped. Support versions
   0 and 1 of `pitm`, `iinf` and `ipma`, 0 to 2 of `iloc`, 2 and 3 of `infe`; others `.Unsupported`.
4. More than `MAX_ITEMS :: 1024` items or properties: `.Unsupported`. This bounds the nested lookups.
5. `iloc`: construction method 0 (file) or 1 (`idat`), else `.Unsupported`. A nonzero data reference is
   `.Unsupported`: it names another file. Each file extent must lie in the file, else `.Truncated`.
   Each `idat` extent must lie in `idat`, else `.Malformed`. An extent length of 0 is `.Malformed`.
6. The primary item is `av01` or `grid`, else `.Unsupported`. It needs one `ispe` with nonzero axes. Its
   size is the `ispe` size, or with a `clap` the clean aperture. That needs denominators of 1 and a size
   of 1 to the `ispe` size, else `.Unsupported`.
7. For **every** `av01` item: exactly one `ispe`; its first extent starts with optional temporal
   delimiter OBUs and then a sequence header OBU that lies in that extent. The size in the sequence header must equal
   the `ispe`, else `.Malformed`. Add `w * h` to `coded` with an overflow check.
8. For a grid: the `dimg` reference has `rows * columns` entries, each an `av01` item; the size in the
   grid payload equals the `ispe`. Else `.Malformed`.
9. `end = len(b)`. Like TIFF, the format has no end mark that would separate trailing bytes.

Sequence header (AV1 specification 5.5): profile 3 bits, still 1, reduced 1. Reduced: level 5. Else:
timing-info flag 1 (set: `.Unsupported`), initial-delay flag 1, operating points minus one 5, and for
each point idc 12, level 5, tier 1 if level > 7, and with the delay flag 1 bit plus 4 more if set. Then
width bits minus one 4, height bits minus one 4, width minus one, height minus one. Check: the probe
files gave 66 x 34 and, for a tile, 1024 x 576, equal to their `ispe`.

### 5.4 Unwritten pixels

In `decode_frame`, for `.AVIF` only and after `hook_prefill`, fill the output with `{255, 255, 255, 0}`. A
premultiplied draw cannot leave that value, because colour never exceeds alpha. After `draw_frame` and
before unpremultiplying, any pixel still holding it makes the result `.Malformed`. `image` is released
by the caller as on every other error.

### 5.5 SVG: `image_codec/svg` and `image_codec/svg/markup`

The restrictions below describe this slice. See [nested SVG](gekko-nested-svg.md)
and [SVG pictures and patterns](gekko-svg-image.md) for the subsequent changes.

A separate package, because `image_codec` must stay free of AppKit (`image_codec/check.py` checks the
linked frameworks). `image_codec.decode` keeps answering `.Unsupported` for SVG.

```odin
package gekko_image_svg

Options :: struct {
	box:    [2]u32,        // required, 1 ..= MAX_AXIS each: the drawing is fitted into it, up or down
	limits: codec.Limits,  // encoded (at most markup.MAX_BYTES), axis, pixels and output apply
	layout: codec.Layout,  // Opaque is Invalid_Argument
	cancel: codec.Cancel,  // polled on entry, before and after the draw
}

available :: proc() -> bool // this system's AppKit reads SVG
decode    :: proc(encoded: []u8, options: Options, allocator := context.allocator) -> (image: codec.Image, err: codec.Error)
```

The result is released with `codec.destroy`. `info.format` is `.Unknown`, `info.width`, `height` and
`displayed` are the output size, `orientation` and `frames` are 1.

Order: options, `markup.prepare`, cancellation poll, autorelease pool, `available` (else `.Unsupported`), `NSImage
initWithData:`, first representation (none: `.Malformed`), its `size`. Both sides must be finite and in
0.001 to 1e6, else `.Unsupported`. Output size `fit_vector(size, box)`: scale by the smaller ratio, round to
nearest, at least 1, at most the box. Then `pixels_ok` and the output limit, **then** the allocation, a
zeroed buffer, a bitmap context in sRGB, `NSGraphicsContext graphicsContextWithCGContext:flipped:` (NO),
save, set current, `drawInRect:`, restore, release. A false result of the draw is `.Malformed`. Restore
runs on every path after the save. All native objects belong to the call. Any thread may call it; the
current graphics context is per thread and is put back.

The portable `markup.check` validates a strict XML subset and checks reference
expansion limits before rasterization. See [SVG pictures with nested references](gekko-nested-svg.md)
for the expansion rules and diagnostics.

| Rule | Error |
| --- | --- |
| More than `MAX_BYTES` (4 MiB), 20000 elements, 64 levels or 256 attributes per element | `.Too_Large` |
| Input ends before the root element closes | `.Truncated` |
| Not strict UTF-8, a NUL, wrong nesting, unquoted or duplicate attribute, text after the root | `.Malformed` |
| Root is not `svg` in namespace `http://www.w3.org/2000/svg` | `.Unsupported` |
| XML declaration with an encoding other than UTF-8, `CDATA`, any other processing instruction | `.Unsupported` |
| `DOCTYPE` outside the restricted SVG PUBLIC form | `.Unsupported` |
| An element outside the list below | `.Unsupported` |
| An element or attribute name with more than one `:`, or with nothing before or after it | `.Malformed` |
| An attribute whose **local name** starts with `on`, or is `src` or `base` | `.Unsupported` |
| An attribute whose **local name** is `href` and whose value is not `#` plus a name, on any element | `.Unsupported` |
| `url(` in any case, in an attribute or `style` text, not followed by optional space or quote and `#` | `.Unsupported` |
| `\` in an attribute, or `\`, `@` or `&` in `style` text (escapes and `@import` could hide a reference) | `.Unsupported` |
| `&` in an attribute other than `&amp; &lt; &gt; &quot; &apos;` | `.Unsupported` |
| `use` and other document-local references that exceed expansion limits, form cycles, or use unsupported placement or attributes | See [nested SVG rules](gekko-nested-svg.md) |

Elements: `svg g defs symbol use title desc metadata path rect circle ellipse line polyline polygon text
tspan linearGradient radialGradient stop clipPath style`, all without a prefix (the root too), and exactly
these prefixed names that editors write and that draw nothing:

- `sodipodi:` `namedview guide`
- `inkscape:` `grid page path-effect perspective`
- `rdf:` `RDF Bag Seq Alt li Description`
- `cc:` `Work License license Agent permits requires prohibits`
- `dc:` `title description format type date creator contributor publisher rights identifier source relation
  language subject coverage`

Any other prefixed element is refused, `dc:image`, `dc:use` and `svg:rect` included. So `script`, `image`,
`foreignObject`, `a`, `filter`, `mask`, `pattern`, `marker` and animation are refused. The reference graph
bounds unfolding before the drawing reaches AppKit.

**Names are matched without namespaces, because AppKit does the same.** The local name is the part after
`:`, or the whole name. Attribute local names are compared without ASCII case; element names exactly.
Which prefix is used, and what it is bound to, never makes a name acceptable. Measured: `<use x:href="#r"/>`
draws the referenced element with `x` bound to the XLink namespace and also with `x` bound to `urn:q`.
`<dc:rect>` draws with `dc` bound to the SVG namespace and also to the Dublin Core one. So neither a check of
the literal `xlink:href` nor an element list open to whole prefixes would hold I6.

Measured without this check: AppKit made no HTTP request for an image, a style import or an external
entity (loopback server, 0 connections). A `file:` image drew the same placeholder whether or not the
file existed. A script did not run. The check means we do not depend on that.

Limit to state in the README: drawing time is bounded by size, element count and pixels, not by a
clock. Hosts decode on a worker.

## 6. Part 4: rounded quads

A host with a borrowed `window.Frame` (`command_buffer`, `pass`, `renderer`) can already do this in **one pass**:

| Step | Call |
| --- | --- |
| Before the pass | `shapes.panel_records`, `shapes.upload`, `text.validate_draws` |
| Open | `gpu.begin_clear(renderer, command_buffer, pass, size, clear)` |
| Square quads | `gpu.emit_quads` |
| Rounded quads | `gpu.restore_full`, `shapes.emit` with a first record and count |
| Text above them | `text.emit_draws` |
| Close | `gpu.end_overlay` |

Spans may alternate as often as needed. `shapes.Fill` is the rounded quad, with radius, clip and
antialiased edge. `text.encode_composite` and `scene_paint` cannot take one between quads and
labels, but a host is not forced to use them. A `radius` on `metal.Quad` was rejected: it would change
the 32-byte record and the packed fast path for every quad, and duplicate `shapes`.

This slice adds a readback test of exactly that sequence and a README section "Rounded quads between
fills and text". The section says that one `shapes.Painter` is needed per frame in flight, because
`upload` replaces records the GPU may still read.

## 7. Part 3: font weight

New file `text/weight.odin`:

```odin
Weight :: enum u8 {Regular, Medium, Semibold, Bold}

// Core Text weight trait of each request.
@(private) WEIGHT_TRAIT := [Weight]f64{.Regular = 0, .Medium = 0.23, .Semibold = 0.3, .Bold = 0.4}
```

| Declaration | Change |
| --- | --- |
| `line_init(line, text, family, size_pt, allocator := ..., weight := Weight.Regular)` | last parameter |
| `font_init(font, family, size_pt, allocator := ..., weight := Weight.Regular)` | last parameter |
| `Font.weight`, `Line.weight: Weight` | last field: the weight of the face in use, so a fallback is visible |
| `scene_paint.Label.weight`, `text_field.Layout_Spec.weight: Weight` | last field |

An out-of-range value is `.Bad_Input`, before anything is created. In `scene_paint.scan_labels` it is
`.Bad_Input`, checked with the tint. In `text_field.spec_valid` it makes the spec invalid (`.Layout`).

`create_font(family, size, weight)`:

1. Build today's font. For `.Regular` return it.
2. Interface font (empty family): copy its descriptor and add the traits dictionary with the weight.
   Named family: a new descriptor with the family name **that Core Text resolved** and the weight.
3. Create the font. If that fails natively, release and return nil. If its family differs from the resolved
   family, release it and return the font of step 1.

**Stated fallback.** The upright face of the same family with the nearest weight. It is never synthesized
and never another family. Measured: Helvetica Neue semibold gives Medium, Helvetica medium gives Bold,
PingFang SC bold gives Semibold, Monaco always Regular. An unknown family is Helvetica as today, now in the
requested weight. `Font.weight` maps the face's trait to the nearest value: below 0.115 Regular, below 0.265
Medium, below 0.35 Semibold, else Bold.

`line_init_font` copies `font.weight`. `fit`, `font_measure`, the rasterizers, `styled` and `emphasis` read the font reference and need no
change. `Emphasis.Bold` stays ink only and may be combined with a weight.

Caches: `scene_paint.Key.weight` is the **requested** weight, in `key_of`, `key_hash` and `key_equal`;
`Key_Observed` gets it too, and `build_sprite` passes it on. `text_field.layout` compares it in both
places (the early return and `respecified`). `shape_line` passes it. No other package in Gekko caches by family.

## 8. Packages, files and proofs

| File | Change |
| --- | --- |
| `dialogs/file_sheet/{file_sheet,native,hooks}.odin` | section 4; test accessor `test_prewarmed() -> bool` |
| `image_codec/container/{types,scan,plan}.odin`, new `scan_bmp.odin`, `scan_avif.odin` | 5.1 to 5.3 |
| `image_codec/{types,decode_darwin}.odin` | 5.1, 5.4 |
| new `image_codec/svg/{types,decode_darwin}.odin`, `image_codec/svg/markup/markup.odin` | 5.5 |
| `text/{line,font}.odin`, new `text/weight.odin`; `scene_paint/{paint,hooks}.odin`; `text_field/layout.odin` | section 7 |
| `image_codec/{Plan,PlanDriver}.lean`, `container/plan_test.odin` | stride rows |
| `tests/file_sheet/{check.py,fixture/main.odin}` | two public names, scenario `prewarm` |
| new `tests/rest_gekko/` | `check.py`, `compose_test.odin`, `prewarm/main.odin` |
| tests beside the code, fixtures in `tests/image_codec/fixtures` | section 9 |
| `mise.toml`, `README.md`, `ODIN-PACKAGES.md`, `docs/migration/gekko-image-codec.md` | tasks and guidance |

New boundaries in `verify:packages`: `image_codec/svg/markup` and `image_codec/svg` import no gpu, metal,
window, ui or text; `markup` is portable. `image_codec` never imports `svg`.

**Lean.** Only `bmpStride` in `Plan.lean`: `w * bpp <= 8 * stride`, `stride % 4 = 0`, `8 * stride < w * bpp + 32`, and with `w < 2^31`,
`bpp <= 32`, `h <= 2^31` the product with the height is below 2^64. Rows `stride w=.. bpp=.. | stride=..` for w in 1, 2, 3, 31, 32, 33, 32768 and
bpp in 1, 4, 8, 16, 24, 32. **No Quint:** prewarm adds one pointer and one flag, and the fixture walks
every transition. The scanners are covered by tests, not proofs.

## 9. Acceptance tests

Expectations come from file bytes written by hand, from a source picture that is known, or from Core Text
called directly by the test. None is copied from the code under test.

| Test | Expects |
| --- | --- |
| Fixture `prewarm` (controlled presenter) | Twice gives one `panels_new`. `begin` uses that panel, creates none and starts one sheet. The next `begin` builds a new one with no old title. A worker gets `.Unavailable` and changes no counter. No application: `.Unavailable`. Failed build: `.Allocation`, then a retry works. Nested `prewarm` is `.Busy`, nested `begin` succeeds. A `begin` that fails in setup releases the panel once. `discard_prewarmed` twice releases once. No window query and no `begins` during `prewarm` |
| `prewarm` program (real AppKit, activation policy Prohibited) | `isVisible` false for every window, application inactive, frontmost process is not this one, before and after `discard_prewarmed`. It never calls `begin`. Prints the build times; no time limit is asserted |
| `scan_bmp_*` | Sizes for each accepted header and depth, both row orders. Every prefix is `.Truncated`. One case per rule of 5.2. Width and height at `max(i32)` do not overflow |
| `bmp_pixels` | Hand-written 2 x 1 and 2 x 2 files at 1, 4, 8, 24, 32 bits exact; 16-bit within 8; top-down equals bottom-up; the 124-byte header with alpha 128 is premultiplied within 1 |
| `scan_avif_*` | 65 x 33, coded 66 x 34. Every prefix `.Truncated`. Patched fixtures: `ispe`, sequence header, item count, extent, data reference, brand, `moov`, method 2, grid count |
| `avif_pixels` | Red top-left quarter on blue, within 6 per channel away from the edges; alpha 128 within 2; `irot` 1 to 3 patched into the file gives the rotated picture, at full and at reduced size; a grid file has the right corners |
| `avif_damage` | 400 single-bit changes with a fixed seed: no crash, no live object, never success with an unwritten pixel. A payload cut whose boxes are patched to fit gives `.Malformed` |
| `formats_opt_in` | With empty `formats`, BMP and AVIF are `.Unsupported`. A huge declared size reaches no native call (`acquired == 0`) |
| `markup_rules` | One accepted drawing and one refused variant per row of the table in 5.5, every prefix not `.None`, references hidden by case, space, quotes, entity and escape. An external reference in `x:href` with `x` bound to XLink and to another namespace, `X:HREF`, `x:src`, `x:base` and `x:onload` are `.Unsupported`; `x:href="#r"` is accepted. `dc:image`, `dc:script`, `dc:rect` and `dc:use` are `.Unsupported`, with `dc` bound to SVG and to Dublin Core; an Inkscape header with `sodipodi:namedview` and `rdf:RDF` metadata is accepted. `x:id` counts for the `use` rule |
| `svg_pixels` | `40 x 20` with a red `20 x 10` rectangle: exact colours in all four quarters at 40 x 20 and 80 x 40; a square box gives 2:1; BGRA and straight layouts; the same on a worker; `box` over the limit allocates nothing |
| `svg_fetches_nothing` | A listener on the loopback interface, named by `href`, `xlink:href` and `x:href` (`x` bound to XLink), and a file reference: each decode is `.Unsupported`, 0 connections |
| `weight_faces` | For the interface font, Helvetica Neue, Helvetica, Menlo and Monaco: PostScript name and advance equal a font the test builds with Core Text and the matching trait; the interface advance grows strictly over the four weights; `Font.weight` shows each fallback; an unknown family in bold is Helvetica Bold |
| `weight_measure_equals_draw` | `line_init`, `line_init_font`, `font_measure` and `fit` agree per weight. Bold ink covers more than regular. `.Regular` equals a call without the parameter in advance and bitmap bytes |
| `weight_in_cache_key` (scene_paint) | Two labels that differ in weight make two sprites, also with colliding hashes; repeated, two hits |
| `weight_respecifies_layout` (text_field) | A change of weight alone rebuilds the rows |
| `rounded_between_quads_and_text` | `gputest/frame`, no window. The sequence of section 6: at a corner the row colour shows, in the middle the card colour, at a glyph the text colour, and a second square quad above the card covers it. One pass |

Mutation controls, each on a private copy; the named test must fail with its own message:

| Control | Change | Test |
| --- | --- | --- |
| `prewarm-leak` | `take_panel` does not clear the slot | fixture `prewarm` |
| `prewarm-thread` | thread check removed from `prewarm` | fixture `prewarm` |
| `bmp-truncated` | step 6 always passes | `scan_bmp_prefixes` |
| `avif-coded` | sequence header size not compared | `scan_avif_mismatch` |
| `avif-unwritten` | the check of 5.4 removed | `avif_damage` |
| `svg-reference` | the `href` rule accepts any value | `markup_rules` |
| `svg-attribute-prefix` | attribute rules compare the full name with `href` and `xlink:href` only | `markup_rules` |
| `svg-element-prefix` | any element with the prefix `dc` is accepted | `markup_rules` |
| `weight-key` | `weight` removed from `key_equal` and `key_hash` | `weight_in_cache_key` |
| `weight-measure` | `font_init` ignores the weight | `weight_measure_equals_draw` |

## 10. Task

```toml
[tasks."verify:rest-gekko"]
description = "Verify the prewarmed file dialog, BMP, AVIF and SVG decoding, font weights and rounded quads in one pass, without a window or dialog, with mutation controls"
depends = ["build:raven"]
env = { MTL_DEBUG_LAYER = "1" }
run = "python -B tests/rest_gekko/check.py"
```

Append `"verify:rest-gekko"` to `[tasks.test] depends`. Add to `verify:packages`, after the existing
`image_codec` lines, and add `--portable image_codec/svg/markup` to its `darwin_imports.py` call:

```sh
production_deps image_codec/svg --require image_codec --require image_codec/svg/markup --forbid gpu --forbid metal --forbid window --forbid images --forbid ui --forbid text
production_deps image_codec/svg/markup --require image_codec/container --forbid gpu --forbid metal --forbid window --forbid images --forbid ui --forbid text
```

## 11. Implementation instructions

Run the prebuild type check after every edit. Use a build only for a test that then runs.

1. Read the safety skill and the GUIDE sections on foreign code, returned values and numbers.
2. **Prewarm.** Implement section 4. In the fixture add `f_app_ready` (switchable) to `install_fake`, a
   hook in `f_panel_new` for the nested calls, and `scenario prewarm`. Add `"prewarm"` to `SCENARIOS` and
   `"discard_prewarmed", "prewarm"` to `PUBLIC_DECLS` (sorted) in `tests/file_sheet/check.py`. Keep "^",
   `rawptr` and `NS.` out of the public part of `file_sheet.odin`: that check rejects them.
3. Write `tests/rest_gekko/prewarm/main.odin`: `sharedApplication`, policy Prohibited, then the checks of
   section 9. It must exit nonzero on any failed check.
4. **BMP.** Add `bmp_stride`, the Lean part and the rows in `PlanDriver.lean` and `plan_test.odin`
   together. Write `scan_bmp` and a `bmp` builder in `tests/image_codec/fixtures/build.odin`.
5. **AVIF.** Write `scan_avif`. Embed three files in `fixtures/embedded.odin`: 65 x 33 opaque, 65 x 33 with
   alpha, and the smallest grid the system encoder makes. Make them once with a scratch program from the
   picture named in section 9 and state that in a comment. Patch copies for the variants.
6. Add the new files through a new `more_files()`. `all_files()` stays: `scan_every_prefix` counts eight.
   Extend `type_name`, `check_bytes` and `decode_frame`. Move `scan`'s dispatch by the smallest edit.
7. **SVG.** Write `markup` first with its tests, then the native part. Use `intrinsics.objc_send` and
   `objc_lookUpClass` as `dialogs/file_sheet/native.odin` does. Link AppKit with a used symbol, because an
   unused framework is dropped. Do not create `NSApplication`.
8. **Weight.** Implement section 7. Check every Core Foundation object for nil and release it on every
   path. Keep `scene_paint.Key` comparisons complete. Update `scene_paint` fixtures only if they list fields.
9. **Rounded quads.** Write `compose_test.odin` and the README section. No production change. If the test
   shows the sequence does not work, stop and report it instead of adding an API.
10. Write `tests/rest_gekko/check.py` in the form of `tests/gekko_ax/check.py`: modes from `check_modes`,
    builds through `shared_build`, tests selected at run time, verdicts from `gate_verdicts`, evidence in
    `.raven/rest-gekko-check.*`. Run Lean on `Plan.lean`, all tests of section 9 and the ten controls. Set
    `IMAGE_CODEC_TEST_HOOKS`, `SCENE_PAINT_TEST_HOOKS` and `FILE_SHEET_TEST_HOOKS` where needed. Independent parts
    run side by side within `shared_build.WIDTH`. A timeout is a failure.
11. Update `mise.toml` (section 10), the README (prewarm, formats, SVG limits, weights, rounded quads),
    `ODIN-PACKAGES.md` and the format list in `gekko-image-codec.md`.
12. Run `verify:rest-gekko`, `verify:file-sheet`, `verify:image-codec`, `test:scene-paint`, `verify:text-field`,
    `test:text`, `test:shapes`, `verify:packages`, `verify:safety` and `verify:check-modes`. Report each result
    and every check that did not run.

## 12. Left open

- BMP with run-length or embedded JPEG/PNG data, and the OS/2 header: refused.
- AVIF sequences, files with major brand `mif1`, HEIC: refused.
- Damage inside an AV1 payload that still decodes to full pixels cannot be detected.
- SVG features outside the list in 5.5, among them filters, masks, patterns and embedded pictures: refused.
- Italic faces, other weights and variable-font axes. `rich` text in Emaki keeps its own font code.
- `scene_paint` has no rounded command. A `ui` command shape would need its own slice.
- How much of the wait remains when AppKit attaches a prewarmed sheet was not measured: no test may show it.

## Gekko gaps

- After the pin moves, Bukko can call `prewarm`, opt in to BMP and AVIF and draw cards with `shapes`.
- Duplicated code seen: Bukko's `canvas_view/builder.odin` has its own rounded-rectangle paths and distance
  function (`rrect`, `rr_distance`), and `text_cover/raster.odin` has `fill_rounded`, both beside Gekko's
  `shapes`. The last one fills CPU pixels, so it is not a direct replacement. Emaki was searched by name
  only. No duplicate between Emaki and Bukko was confirmed in this slice.
