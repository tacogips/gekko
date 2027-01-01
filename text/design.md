# Single-line text for Gekko

Design for macOS, Odin dev-2026-12. Keep the package, embedded Metal shader, tests and future Lean model in `text/`. Use `core:sys/darwin/CoreText` (CT), `core:sys/darwin/CoreFoundation` (CF), `core:sys/darwin/CoreGraphics` (CG), `vendor:darwin/Metal` (MTL) and `import metal "../metal"`. The snapshots in `.raven/bindings` are inspection aids only. No additional dependencies, window, event loop or changes to the renderer are needed.

## Rust contracts and client responsibilities

| Local reference | Behavior to preserve |
| --- | --- |
| `../emaki-legacy/crates/emaki-gpui/src/kit/input.rs`, `byte_to_utf16`, `utf16_to_byte` and range helpers | Clamp to the end and round interior positions down to the start of the scalar. Convert each endpoint of a half-open range independently. In `a😀b`, bytes 1..5 correspond to UTF-16 units 1..3. Byte 3 and unit 2 both map to 1 in the other coordinate system. |
| Same crate, `kit/text_element.rs` and `kit/rich_editor/rich_text_element.rs` | Emaki looks up x at display byte indices, including the end, and subtracts fragment origins. Return line-local positions. The editor maps document offsets through tab expansion, wrapping and fragment splits, and owns selection and IME state. |
| `../bukko-legacy/src/ui/knowledge_paint.rs` | Center labels using shaped advance and an explicit line height, and reshape candidate strings when fitting an ellipsis. Leave whitespace folding, truncation, zoom and height policy with Bukko. |
| `../bukko-legacy/src/ingest/pdfkit_text.rs`, `utf16_match_ranges` | PDFKit ranges count UTF-16 units. In `𠮷野 Lean` the L starts at unit 4 and byte 8. Convert against the exact string searched. |
| Local Cargo registry, `gpui-0.2.2/src/platform/mac/text_system.rs`, `layout_line` | Shape an attributed string with Core Text. Preserve native glyph substitution, fallback and visual run order. GPUI remaps UTF-16 glyph indices and inserts separators between certain runs. With one style, keep the original string intact and retain the CTLine for both queries and drawing. |

## Package interface and units

Proposed calls below omit Odin error return syntax. Constructors initialize empty caller-owned records and return a checked error. Queries borrow an immutable line. Use signed `int` offsets, f64 logical points and straight normalized RGBA input. The view origin is top left, x increases rightward and y increases downward.

| Call | Contract |
| --- | --- |
| `line_init(&line, utf8, family, size_pt, allocator)` | Shape one unwrapped line. Empty family selects the system UI font. Expose the resolved family so substitution is observable. |
| `font_base(family, size)` | Resolve a borrowed family name with Core Text. Empty selects the system UI font. On success release the returned reference with `CF.Release`. On failure the reference is nil. |
| `font_match(base, size, weight, italic)` | Borrow a Core Text base font and return a +1 font in its resolved family. Release it with `CF.Release`. Weight must be finite and in 1–1000. The matcher prefers slant, then the nearest weight, and retunes a variable face along its weight axis. |
| `font_families(allocator)` | Copy the installed family names in Core Text order. Delete each nonempty name and the slice with the supplied allocator. |
| `font_axes(font)` | Read sorted axes from a borrowed Core Text font into a value record, including each axis's minimum, default and maximum. No borrowed storage is returned. |
| `metrics(&line)` | Advance including trailing spaces, ascent and descent as positive distances, native leading and trailing whitespace width. Default height is ascent + descent + max(0, leading). |
| `byte_to_utf16(&line, b)`, `utf16_to_byte(&line, u)` | Total scalar conversions. Use the same functions for range endpoints. |
| `caret_at(&line, b, affinity)`, `hit_test(&line, x_pt)` | Return a safe byte, UTF-16 offset, actual x and primary or secondary affinity. x is relative to the line pen origin. Reject nonfinite input. |
| `rasterize(&bitmap, &line, rgba, scale, allocator)` | Produce top-down premultiplied BGRA bytes, stride, pixel dimensions, scale and signed pixel offset from the baseline pen. |
| `painter_init(&painter, &renderer)`, `upload(&sprite, &painter, &bitmap)` | Share the existing device. A sprite owns an immutable texture and copies placement metadata. |
| `encode(&painter, cmd, target, logical_size, draws)` | Each draw borrows a sprite and supplies a baseline point and effective `metal.Rect` clip. Append in slice order over initialized content. Caller submits the command buffer. |

For a height H and top y, set baseline y to `y + (H - ascent - descent)/2 + ascent`. For Bukko use H = 1.25 times the logical font size and pen x = center.x − advance/2. For Emaki subtract pen x from pointer x before hit testing. Add the pen back for drawing the caret. Scale only when rasterizing and placing pixels.

## Shaping and index tables

1. Validate UTF-8 strictly, including the family. Accept encoded U+FFFD and embedded NUL in text. Reject hard breaks (LF, VT, FF, CR, NEL, LS, PS), nonfinite or nonpositive size, and unrepresentable lengths. Preserve normalization, whitespace and original byte order. Decode once into increasing prefix pairs starting at (0,0). Add the decoded byte length and one UTF-16 unit for BMP scalars or two for supplementary scalars. Include the final pair exactly once.
2. Use `CF.StringCreateWithBytes` with explicit byte length, UTF-8 and external representation false. Check `CF.StringGetLength` and the attributed length against the last pair. Use `CT.FontDescriptorCreateWithAttributes` with `CT.kFontFamilyNameAttribute` and `CT.FontCreateWithFontDescriptor`, or `CT.FontCreateUIFontForLanguage` for the default. Allow native family substitution and per-glyph fallback.
3. Populate a mutable attributed string over the full UTF-16 range with `CT.kFontAttributeName` and `CT.kForegroundColorFromContextAttributeName` true. Freeze it before `CT.LineCreateWithAttributedString`. Query `CT.LineGetTypographicBounds` and `CT.LineGetTrailingWhitespaceWidth`. Check finite results. For empty text use font metrics, zero advance, a single stop at zero and an empty sprite. Spaces may have advance without ink.
4. For either scalar conversion clamp negatives to zero, binary search the requested column for the last prefix ≤ input and return its partner. Never pass an arbitrary byte offset to CT. A scalar boundary inside a composed sequence remains valid for conversion.
5. Build a separate caret table by walking `CF.StringGetRangeOfComposedCharactersAtIndex` from unit zero to length. Require contiguous, advancing, in-range spans with exact scalar endpoints. Never query at length. Include both outer boundaries. Conservatively merge adjacent spans where necessary to keep combining marks, variation selectors, emoji modifiers, keycaps, paired regional indicators and emoji ZWJ chains together. Pair regional indicators from the start of each consecutive run. Fail closed on inconsistent native ranges. Do not infer caret stops from glyph count or split surrogate pairs.
6. Fill the stop positions in one pass, so a line costs time linear in its length. An ASCII line with one glyph per byte and every advance the font's own (a tab may widen) takes glyph positions from its runs, and its end is the last position plus advance, with no caret query. Any other line takes one `CT.LineEnumerateCaretOffsets` pass, where a stop takes the offset of its character's leading edge only when that equals the trailing edge of the character before. Every other stop, including the end of the line, asks `CT.LineGetOffsetForStringIndex` with secondary output. Lines for which the pass is not known to give the same values ask for every stop: a soft hyphen or bidi control in the text, a glyph run with any status (right to left, not monotonic, transformed), or a system UI font line that opens with a full-width bracket or quote (Core Text trims the line start). The values are equal to the per-index query, with no tolerance. Glyph positions from the runs are not caret offsets: Core Text places the caret of a kerned pair between them. Keep both distinct finite positions. For byte lookup floor to the preceding safe stop and default to primary if there is no alternate. For hits sort candidates by visual x, find the nearest x on either side and consider all coincident entries. Outside hits choose the visual extreme. Break distance ties by matching the safe index suggested by `CT.LineGetStringIndexForPosition`, then primary affinity, then smaller byte. Ignore negative, out-of-range or unsafe hints. Logical indices can decrease across the screen. Coincident positions need only round-trip visually. A bidi selection can require several visual spans.

## Raster and placement

Snapshot scale as (target width / logical width, target height / logical height) from actual extents, both finite and positive. Reject stale sprite scales after resize. Snap the baseline once per axis with floor(point × scale + 0.5). Keep glyph advances fractional.

Measure `CT.LineGetImageBounds` in a compatible scratch bitmap context with identity text matrix and pen zero. Union finite nonempty ink bounds with the typographic box to retain negative bearings, fallback glyphs, accents and descenders. In baseline-relative y-up points convert x edges to [floor(minX × sx), ceil(maxX × sx)) and y edges to [floor(−maxY × sy), ceil(−minY × sy)). Pad by one device pixel on each side. Store left L and top T. Handle null ink as empty for inkless lines. Reject invalid measurements and check all float conversions, dimensions, stride, allocation products and destination additions for overflow.

Zero the buffer. Use `CG.BitmapContextCreate` with device RGB, 8 bits per component, 32-bit little endian and premultiplied first alpha. Use grayscale antialiasing without LCD smoothing. In the default y-up bitmap context translate by (−L, height + T) pixels, scale by (sx, sy), set identity text matrix and pen zero, then call `CT.LineDraw` once. This puts the baseline at row −T from the top. Preserve native color emoji. Set opaque foreground RGB and apply requested opacity once to all four premultiplied channels after drawing, including color glyphs. Flush and release the context before reading or freeing storage. A zero-opacity draw is empty.

## Metal composition

Use `metal.Renderer` for device and queue and `metal.PIXEL_FORMAT` for BGRA8Unorm. Upload level zero with `replaceRegion_mipmapLevel_withBytes_bytesPerRow` to a shared ShaderRead 2D texture on supported devices. For devices requiring private textures, copy rows into a shared staging buffer with 256-byte aligned pitch and blit to a private texture before sampling on the same queue. Finish upload encoding before rendering. No texture allocation for empty sprites.

`metal.encode_quads` clears and stores its attachment. Use it first for backgrounds. Start a separate Load/Store pass on the same initialized single-sample target and command buffer. Validate device, format, extents and resources before encoding. Never call the clearing pass between text draws. This interface supports a background followed by ordered text. Arbitrary interleaving with fresh quad passes would require a load-preserving quad API.

Compute the full sprite origin as snapped pen + (L,T). Use `metal.quad_pixel_box` with viewport bounds, opaque white and the logical clip to obtain the half-open pixel clip. Intersect with the signed sprite box before converting to unsigned scissor values. Skip empty intersections. Draw a four-vertex strip with the full sprite geometry and scissor, retaining the original texture origin. Map pixel edges to NDC (2x/W − 1, 1 − 2y/H). The embedded MSL fragment reads the texel at floor(fragment position) − original origin. Use copied constants with matching Odin/MSL size and offsets. No rescaling of clipped content or second Y flip.

Use Add with One and OneMinusSourceAlpha for both RGB and alpha. For premultiplied source (S,a) and destination (D,b), expect (S + D×(1−a), a + b×(1−a)) with UNorm rounding. The solid quad pipeline accepts straight color and would multiply the ink alpha twice.

## Ownership and failure paths

- Keep owning records at stable addresses and never shallow-copy them. Line owns its font, CTLine, CF string, resolved name and tables. Inputs are borrowed only during construction. Bitmap owns its bytes independently. Save the allocator in each owner and require it to outlive the allocations. Release temporary descriptors, dictionaries and attributed strings after use. Balance Create/Copy and retain exactly once. Get results and attribute constants are borrowed.
- Painter borrows the ready renderer and owns its pipeline. Release new library and function objects after pipeline creation. Use scoped autorelease pools. Release temporary upload storage after synchronous copying or let a retained-reference command buffer retain staged resources through completion. Never overwrite in-flight textures. Keep sprites alive through encoding and drain outstanding submissions before painter and renderer teardown.
- Provide matching `line_destroy`, `bitmap_destroy`, `sprite_destroy` and `painter_destroy` that reset records. Unwind partial initialization in reverse order. End each started encoder once, return stage-specific errors and discard failed uncommitted work. Keep layout and drawing serialized by the caller. No implicit global cache.

## Proof obligations and verification plan

In `text/Index.lean` model a list of scalar width pairs (1,1), (2,1), (3,1), (4,2) over Nat. Define prefix sums B and U up to n and predecessor ranks rB and rU capped at n. Prove strict growth on 0..n by positivity. By induction on the list show each rank is in range, its prefix ≤ input and either it equals n or the next prefix exceeds the input. Deduce uniqueness, monotonicity, zero and saturation. Define F(b) = U(rB(b)) and G(u) = B(rU(u)). Prove both output bounds, F(B(i)) = U(i), G(U(i)) = B(i) for i ≤ n, and for arbitrary inputs

- G(F(b)) = B(rB(b))
- F(G(u)) = U(rU(u))

These projections are idempotent and preserve ordered range endpoints. Include the empty list and interior surrogate case. Odin clamps signed negatives before entering this model. Tests must connect decoding and binary search to the model. The proof does not establish CF segmentation, font behavior or GPU correctness.

**CPU tests.** Compare both searches at every offset through two past end with an independent linear scan. Include negative and maximal int, empty, NUL, malformed UTF-8, hard breaks, ASCII, `a😀b`, `𠮷野 Lean`, decomposed accents, flags, skin tones, family ZWJ sequences, ligatures, trailing spaces, pure RTL and mixed Hebrew/Latin. Sweep visual x including outside limits and ties. Require a legal nearest stop and check secondary positions without assuming logical monotonicity. Check metric changes with size, substitution, ink overhang, baseline orientation using an asymmetric descender, transparent padding and RGB ≤ alpha. Exercise repeated teardown and failed allocations with a tracking allocator.

**Offscreen GPU test.** Render a half-opacity colored `Fg` at a nonzero baseline in a 160×64 point viewport at 2×. Clear via the quad pass to transparent and then in a separate case to a known opaque color. Use a private render target and blit into a shared buffer with checked 256-byte aligned rows. Commit, wait and require Completed before inspecting BGRA bytes. Derive expected pixel positions independently from the requested pen and bitmap bearings. Require visible ink, partial alpha, untouched background and agreement with CPU source-over within two channel values. Choose a clip through measured ink with nonzero samples on both sides. Require excluded pixels unchanged and retained pixels identical to the unclipped result. Shift the pen by (3,2) points and require a (6,4) pixel translation. Repeat at 1×, with negative origin, empty clip and overlapping sprites in reversed order. Missing Metal access fails verification.

**Future foreground checks** from the repository root, after implementation, with the pinned mise tools active. Record each final exit status and complete stdout/stderr log under `.raven/`. A pending process, incomplete log or failed command cannot pass. The pinned `vendor/raven/cli/lean.odin` prove path checks warnings and audits axioms. Use no proof placeholders.

```sh
mise run build:raven
odin check text -no-entry-point -vet
odin test text -out:.raven/text-test
.raven/raven lean prove text/Index.lean
```
