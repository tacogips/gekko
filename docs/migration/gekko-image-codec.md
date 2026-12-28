# Bounded image decode and encode

Status: the Gekko side of slice `gekko-image-codec` is implemented on base `5a7fe713` and passes
`mise run verify:image-codec`. No consumer has migrated: every row of the
[migration table](#migration-table) and every [Gekko gap](#gekko-gaps) is still open.
Consumers were read at Emaki `56306a37` and Bukko `b299628c`, both on `migration/odin`.
"Must" marks a requirement. "Measured" marks a result from the scratch probes described under
[Design evidence](#design-evidence); the gate must reproduce it.

## Current gap

Gekko has no encoded-image support. `images/upload.odin` accepts only raw RGBA8, and no production
Gekko file calls ImageIO. Emaki and Bukko therefore carry four private decoders and two encoders.

| Site | What it does |
| --- | --- |
| Emaki `odin/page_images/native_darwin.odin:376`, `render_darwin.odin:81`, `:238` | Probe, bounded thumbnail to an exact size, straight RGBA |
| Emaki `odin/mac/imageio/keys.odin` | Shared ImageIO key globals |
| Emaki `odin/pdf_source/render.odin:94` | sRGB bitmap context for PDF drawing. It decodes and encodes nothing. |
| Bukko `odin/cover_cache/native_darwin.odin:73`, `:105`, `:182` | Probe, full decode, PNG encode |
| Bukko `odin/image_book/imageio.odin:133`, `:234` | Full decode, software orientation |
| Bukko `odin/reader_capture/native.odin:168`, `:226`, `:330` | Probe, full decode, PNG encode |
| Bukko `odin/canvas_thumbs_source/convert.odin:52`, `document.odin:448` | RGBA to BGRA, clip decode through `cover_cache` |

### Defects found while reading them

1. **Truncated files decode as success.** Every decoder relies on `CGImageSourceGetStatus` and
   `GetStatusAtIndex`. Measured: with `CGImageSourceCreateWithData` both return 0 for a PNG cut at
   25, 50, 75 or 90 percent and for a TIFF cut by one byte. ImageIO still returns an image, and
   drawing it writes nothing, so the user gets a transparent picture. A cut baseline JPEG reports
   -5 only after decoding, and a cut progressive JPEG sometimes never does. Only `image_book`
   avoids this, because `container.odin` checks the framing first.
2. **Wrong blend constant.** Bukko's `K_BLEND_COPY :: 1` is `kCGBlendModeMultiply`; copy is 17
   (`cover_cache/native_darwin.odin:57`, `image_book/imageio.odin:63`, `reader_capture/native.odin:94`,
   `reader_capture/consumer/decode.odin:90`). It is correct only because the buffers start at zero.
3. **Probing decodes.** `cover_cache/native_darwin.odin:73` calls `CreateImageAtIndex` to learn the
   size, before its pixel limit is applied.
4. **Orientation is ignored** by `cover_cache`, so a rotated JPEG cover or clip appears sideways.
5. **Key globals cannot be declared twice.** Measured: two packages that both declare
   `kCGImagePropertyPixelWidth` fail to link at `-o:speed`. A Gekko copy of those declarations would
   break any program that still links `emaki/odin/mac/imageio`.

### What each implementation guarantees

| | Emaki page_images | cover_cache | image_book | reader_capture |
| --- | --- | --- | --- | --- |
| Types | PNG, JPEG, WebP, TIFF for decks; GIF instead of TIFF inline | Anything ImageIO opens | PNG, JPEG, WebP, must match extension | PNG, JPEG, WebP |
| Encoded limit | 64 MiB; inline 16 MiB | Set by caller | 64 MiB | 64 MiB |
| Axis, source pixels | 32768, 64 Mi | none, 32 Mi | 16384, 32 Mi | 16384, 16 Mi |
| Output limit | 16384 axis, 16 Mi pixels, or caller budget | 32 Mi pixels | 128 MiB | 16 Mi pixels |
| Size | Exact target through a thumbnail | Full | Full | Full, must equal expected |
| Orientation | Applied by ImageIO | Ignored | Applied in software, checked against container | Applied in software, checked against facts |
| Output | sRGB, straight RGBA | sRGB, premultiplied RGBA | sRGB, premultiplied RGBA | sRGB, straight RGBA |
| Frames | First | First | Exactly one | Exactly one |
| Truncation | Not detected | Not detected | Detected | Not detected |
| Trailing bytes | Accepted | Accepted | Refused | Accepted |
| Cancellation | 7 points, wins over failure | Caller, between calls | Caller, between calls | Caller, between calls |
| Faults | Nth acquisition, live count | none | 5 named sites | 11 named sites |
| Encode | none | PNG, straight, 2 MiB | none | PNG, straight, caller cap, reusable buffer |

No production code encodes JPEG today. Only test fixtures do
(`image_book/fixture_test.odin:128`, `image_reader/consumer/fixture_test.odin:183`).

## User journey

1. A worker thread receives encoded bytes from a file, archive or attachment.
2. It calls `probe` to lay out the picture: type, stored size, displayed size, frame count.
3. It calls `decode` with limits and a target size. It gets one owned sRGB buffer, or one reason.
4. A Metal host passes the image to `texture.upload`. A headless host uses the pixels directly.
5. To save or copy a picture it calls `encode` and gets PNG or JPEG bytes within its limit.

The user sees upright, correctly coloured pictures. A half-downloaded file is reported as damaged
rather than shown as an empty box.

## Decisions

Where the implementations disagree:

| Topic | Kept | Option |
| --- | --- | --- |
| Framing | `image_book`: the container must be complete | none |
| Trailing bytes | Accepted, since cameras append data | `trailing = .Reject` |
| Animation | Emaki: decode frame 0 | `animation = .Reject` |
| Orientation | Applied once | `orientation = .Ignore` |
| Types | Closed set of five | `formats` |
| Alpha, channel order | Premultiplied RGBA8 | `layout` |
| Size | Full | `Fit` or `Exact` |
| PNG scanline stream | Not inflated twice | `verify = .Stream`, from `image_book` |
| Encoded bytes | Emaki: borrowed, no copy | none |
| Cancel and failure together | Emaki: cancellation wins | none |

Other choices:

- **A pure package decides before any native call.** `image_codec/container` finds the type, size and
  completeness from the bytes. Limits are therefore checked before ImageIO sees the data.
- **One orientation mechanism.** ImageIO never transforms. The drawing transform applies orientation
  for both full and reduced decodes. Measured: exact for all eight values, up to 4000 by 3000.
  This replaces two software permutations and their scratch bitsets.
- **Keys come from `dlsym`.** This avoids defect 5, so Gekko and the old packages can coexist while
  consumers migrate one at a time.
- **No resize primitive.** `Exact` covers bounded decoding. The CPU area averages stay in Bukko.
- **No Quint model.** Each call is synchronous, owns everything it creates and keeps no state.

## Packages

| Package | Contents | Must not import |
| --- | --- | --- |
| `image_codec/container` | Types, limits, framing scan, size plan, PNG stream check, unpremultiply | any Apple framework |
| `image_codec` | `probe`, `decode`, `encode` over ImageIO and CoreGraphics | gpu, metal, window, images, ui, text |
| `image_codec/texture` | One upload helper | window, ui, text |
| `image_codec/consumer` | Headless example and gate | as `image_codec` |

## Public API

```odin
package gekko_image_codec // Format through Info are aliases of the container package

Format  :: enum u8 {Unknown, PNG, JPEG, WebP, GIF, TIFF, BMP, AVIF}
Formats :: bit_set[Format; u8]

Error :: enum u8 {
	None,
	Invalid_Argument, // caller error: bad option, stride, extent or quality
	Unsupported,      // unknown type, type not in `formats`, or refused animation
	Malformed,        // complete but contradictory or undecodable
	Truncated,        // the data ends before its container does
	Too_Large,        // a limit was exceeded, including the encoded output limit
	Out_Of_Memory,    // the supplied allocator refused
	Cancelled,
	Native,           // a framework object could not be created
}

// Ceilings. A zero field in Limits selects the ceiling; a larger value is Invalid_Argument.
MAX_ENCODED :: 64 << 20  // bytes
MAX_AXIS    :: 32768
MAX_PIXELS  :: 64 << 20
MAX_OUTPUT  :: 256 << 20 // bytes

Limits :: struct {
	encoded: int, // input bytes
	axis:    u32, // each stored and each output axis
	pixels:  u64, // stored pixels
	output:  int, // decoded bytes
}

Channels :: enum u8 {RGBA, BGRA} // byte order in memory; alpha is always the fourth byte
Alpha    :: enum u8 {Premultiplied, Straight, Opaque} // Opaque: ignore the alpha byte; encode only
Layout   :: struct {channels: Channels, alpha: Alpha}

Fit   :: struct {width, height: u32} // largest proportional size inside the box, never enlarged
Exact :: struct {width, height: u32} // displayed size; may distort or enlarge
Size  :: union {Fit, Exact}          // nil: full size

Cancel :: struct {ctx: rawptr, poll: proc(ctx: rawptr) -> bool} // nil poll: never cancelled

Options :: struct {
	formats:     Formats, // empty: all five
	limits:      Limits,
	size:        Size,
	layout:      Layout,
	animation:   enum u8 {First_Frame, Reject},
	orientation: enum u8 {Apply, Ignore},
	trailing:    enum u8 {Allow, Reject},
	verify:      enum u8 {Framing, Stream},
	cancel:      Cancel,
}

Info :: struct {
	format:                  Format,
	width, height:           u32, // stored
	displayed:               [2]u32, // after orientation
	orientation:             u8,  // 1 ..= 8; 1 when absent
	frames:                  int, // frames or pages reported by ImageIO, at least 1
}

Image :: struct {
	data:          []u8,
	width, height: u32,
	stride:        int, // always 4 * width
	layout:        Layout,
	info:          Info,
	allocator:     runtime.Allocator,
}

View :: struct { // borrowed pixels to encode
	data:          []u8,
	width, height: u32,
	stride:        int, // >= 4 * width; the last row needs no padding
	layout:        Layout,
}

Encode_Options :: struct {
	format:    Format, // PNG or JPEG
	quality:   f32,    // JPEG only: 0 < quality <= 1
	max_bytes: int,    // required: 1 ..= MAX_ENCODED
	cancel:    Cancel,
}

probe       :: proc(encoded: []u8, options: Options = {}) -> (Info, Error)
decode      :: proc(encoded: []u8, options: Options = {}, allocator := context.allocator) -> (Image, Error)
destroy     :: proc(image: ^Image) // nil, zero and repeat are harmless
encode      :: proc(view: View, options: Encode_Options, allocator := context.allocator) -> ([]u8, Error)
encode_into :: proc(dst: []u8, view: View, options: Encode_Options) -> (n: int, err: Error)
```

```odin
package gekko_image_texture

// Creates a +1 texture; release it with gpu.release_texture. Pass `alpha` to images.Draw.
// BGRA images are Unsupported because images.upload_rgba8 creates RGBA8Unorm textures.
upload :: proc(device: ^gpu.Device, image: codec.Image) -> (texture: ^gpu.Texture, alpha: images.Alpha, err: images.Error)
```

### Contract

- Pixels are 8-bit sRGB, top row first. Untagged data is treated as sRGB by ImageIO; tagged data is
  converted. Values outside sRGB are clipped.
- Premultiplied values are `(c * a + 127) / 255`. Straight output is
  `min(255, (255 * p + a / 2) / a)`, and `0, 0, 0, 0` where `a = 0`. This is the rounding Emaki and
  Bukko already use.
- `Fit` floors the scaled axis and never returns zero. `Exact` lets a consumer keep its own rounding.
- Reduced sizes use a thumbnail request with the smallest sufficient edge, then one high-quality
  draw. A target that needs the full edge uses the full decode.
- `probe` applies every check that `decode` applies before decoding, except that it ignores `size`,
  `layout`, `limits.output` and `verify`.
- `encode_into` writes at most `len(dst)` bytes; `max_bytes` further limits it. On error `n` is 0 and
  `dst` is unspecified. `Too_Large` means the output did not fit, so a caller may retry smaller.
- JPEG has no alpha, so JPEG requires `alpha = .Opaque`. PNG accepts all three.
- Encoded files contain pixels and an sRGB tag only. No source metadata is copied.
- Decode with `alpha = .Opaque` is `Invalid_Argument`.

### Order of checks in `decode`

| Step | Failure |
| --- | --- |
| 1. Cancel at `Entry` | `Cancelled` |
| 2. Options | `Invalid_Argument` |
| 3. `len(encoded) <= limits.encoded` | `Too_Large` |
| 4. `container.scan` | `Unsupported`, `Truncated`, `Malformed` |
| 5. Type in `formats`; trailing bytes | `Unsupported`; `Malformed` |
| 6. Stored axes and pixels | `Too_Large` |
| 7. `verify = .Stream` on PNG | `Malformed`, `Out_Of_Memory` |
| 8. Source object, ImageIO type equals the scanned type | `Malformed` |
| 9. Frame count 0; more than 1 with `.Reject` | `Malformed`; `Unsupported` |
| 10. Properties: integral, sizes equal the scan, orientation in 1 to 8 | `Malformed` |
| 11. Cancel at `After_Source` | `Cancelled` |
| 12. Output size: axes, then bytes | `Too_Large` |
| 13. Decode frame 0, then recheck status and returned size | `Malformed` |
| 14. Cancel at `After_Decode`, then allocate zeroed output | `Cancelled`, `Out_Of_Memory` |
| 15. Colour space, context, transform, draw; release the context | `Native` |
| 16. Cancel at `After_Draw`; convert to straight, polling every 64 rows; cancel at `Publish` | `Cancelled` |

A cancellation seen while reporting a failure from step 8 onward replaces that failure.
A call already inside ImageIO cannot be interrupted.

### Framing scan

`scan :: proc "contextless" (b: []u8) -> (Scan, Error)` with
`Scan :: struct {format: Format, width, height: u32, end: int}`. It never allocates. `end` is the
first byte after the container; trailing bytes mean `end < len(b)`.

Every read goes through `range_ok(len, at, n)`, which is false when bytes are missing. Missing bytes
are always `Truncated`. Input shorter than a signature is `Truncated` if it is a prefix of one,
which includes empty input, and otherwise `Unsupported`.

| Type | Rule |
| --- | --- |
| PNG | Signature; 13-byte `IHDR` first; every chunk CRC; at least one `IDAT`; empty `IEND` ends it. Length above `0x7FFFFFFF`, a bad CRC, a second `IHDR` or a zero axis is `Malformed`. |
| JPEG | `FF D8 FF`; walk segments by length; one frame header with nonzero axes; entropy data skipped by byte stuffing; at least one scan; the first structural `EOI` ends it. Height 0 (DNL) is `Unsupported`. |
| WebP | `RIFF`, size, `WEBP`. The container is `size + 8` bytes. Chunks with padding must fit inside it. Size comes from `VP8X`, else `VP8L`, else `VP8 `. `VP8X` without image data is `Malformed`. |
| GIF | `GIF87a` or `GIF89a`; screen size nonzero; colour tables; extension and image blocks; at least one image; trailer `3B` ends it. |
| TIFF | `II*\0` or `MM\0*`; first directory; tags 256 and 257; strip pairs 273/279 or tile pairs 324/325 with equal counts; every strip or tile inside the data. BigTIFF is `Unsupported`. `end` is `len(b)`, so trailing bytes are never reported. |

`png_stream_check` is a port of Bukko `image_book/container.odin` (`png_stream_check`, `png_raw_size`
and the allocator watch). It inflates into a counting writer and requires the exact scanline byte
count, a valid Adler-32 and no leftover input.

`Options`, `Info` and their member types are declared in `image_codec/container` and aliased by
`image_codec`. `Info.displayed` is the size a full decode returns, so with `orientation = .Ignore` it
equals the stored size; `Info.orientation` still reports the file's value.

## Ownership and failure

- `encoded` is borrowed for the call. `CFDataCreateWithBytesNoCopy` uses `kAllocatorNull`, and every
  object that could refer to it is released before return.
- Every call opens its own autorelease pool, so a plain worker thread is enough.
- Each Create or Copy result is released once, in reverse order. The bitmap context is released
  before the pixels are converted, moved or freed.
- Output memory must be zeroed. A failed decode can draw nothing, and the buffer must not expose old
  memory.
- On any error the result is zero and nothing is owned.
- Calls share no mutable state and may run on any number of threads. One `Image` is not synchronized.
- Peak memory is the output, plus ImageIO's decoded source of up to 8 bytes per stored pixel, plus
  the inflate window and joined `IDAT` data for `.Stream`. `encode` also holds one `max_bytes` buffer.
- A nil source, properties, frame or thumbnail is `Malformed`, because the data caused it. Any other
  nil object is `Native`.

## Files

| File | Change |
| --- | --- |
| `image_codec/container/types.odin` | Types, ceilings, `limits_resolve` |
| `image_codec/container/scan.odin` | `scan` and one procedure per type |
| `image_codec/container/plan.odin` | `range_ok`, `pixels_ok`, `fit_box`, `thumbnail_edge`, `output_size` |
| `image_codec/container/png_stream.odin` | `png_stream_check`, `png_raw_size` |
| `image_codec/container/pixels.odin` | `unpremultiply_row` |
| `image_codec/container/{scan,plan}_test.odin` | Pure tests |
| `image_codec/types.odin` | Aliases, `Image`, `View`, `Encode_Options`, `destroy` |
| `image_codec/native_darwin.odin` | Bindings missing from `core:sys/darwin`, keys, acquire and release |
| `image_codec/decode_darwin.odin`, `encode_darwin.odin` | Public procedures |
| `image_codec/hooks.odin` | Test hooks, `#config(IMAGE_CODEC_TEST_HOOKS, false)` |
| `image_codec/Plan.lean`, `PlanDriver.lean` | Proofs and rows |
| `image_codec/texture/upload_darwin.odin` | Upload helper |
| `image_codec/consumer/main.odin` | Headless consumer |
| `image_codec/check.py` | Gate |
| `tests/image_codec/*_test.odin` | Native tests |
| `tests/image_codec/fixtures` | File builders and embedded files, shared with the scan tests |
| `tests/image_codec/device` | Device test for upload, run alone |
| `tests/imports/imports_test.odin` | Import the three packages; expect hooks off |
| `mise.toml`, `ODIN-PACKAGES.md`, `README.md` | Tasks, boundary note, one-line description |

## Lean

`image_codec/Plan.lean` already compiles under the pinned Lean with `-DwarningAsError=true`; start
from `lean/Plan.lean` in the notes directory. It proves over `Nat`:

- `rangeOk_iff`: the subtraction form is exactly `at + n <= len`.
- `pixelsOk_iff`, `bytes_fit`: the division form is the product test, and output fits 256 MiB.
- `fit_inside`: a fitted size is nonzero, inside the box and never larger than the source.
- `edge_bounds`, `edge_sufficient`, `edge_least`: the thumbnail edge is enough and minimal.

It proves nothing about ImageIO, the scanners, pixel values or lifetime. `PlanDriver.lean` prints
rows as `region_blur/PlanDriver.lean` does. `plan_test.odin` must enumerate the same keys itself.

| Row | Values |
| --- | --- |
| `range len at n` | `len` 0, 1, 12, 100; `at` 0, 1, 11, 12, 100, 101; `n` 0, 1, 12, 88, 4294967295 |
| `pixels w h` | axes 0, 1, 2048, 8192, 32768, 32769, squared, at both ceilings |
| `fit w h bw bh` | sources 1x1, 2x1, 3x7, 4000x3000, 32768x1, 1x32768; boxes 1x1, 2x2, 280x1024, 1120x1120, 32768x32768 |
| `edge d e w h` | sources as above; targets 1x1, 2x2, 32x24, 100x100, 160x120 |

## Acceptance tests

Expected values must not come from ImageIO, CoreGraphics or the code under test. Independent sources
are hand-written fixtures, Odin's `core:image/png` and `core:image/jpeg`, and arithmetic in the test.

### Fixtures

Build PNG, TIFF, GIF and EXIF blocks in the test with stored deflate and explicit CRCs. Emaki
`odin/page_images/fixtures/fixtures.odin` is a usable model. Embed three files as hex literals from
`fixtures/` in the notes directory:

| File | Content |
| --- | --- |
| `still.webp` | 5x3 lossless; pixel `(x, y)` is `(50x + 5, 90y + 7, 20xy + 9)` |
| `anim.webp` | 5x3, 2 frames; frame 0 equals `still.webp`, frame 1 is its complement |
| `two.jpg` | 16x8, 4:4:4; left half (200, 100, 50), right half near (20, 41, 220) |

For JPEG orientation, insert this after `FF D8`, with `OO` the orientation:
`FFE1 0022 457869660000 4D4D002A00000008 0001 0112 0003 00000001 00OO 0000 00000000`.

The two-frame GIF is `GIF89a`, a 1x1 screen, a black and white table, then images with LZW bytes
`02 02 4C 01 00` (white) and `02 02 44 01 00` (black), then `3B`.

### Cases

| Test | Independent expectation |
| --- | --- |
| `scan_every_prefix` | For every fixture and every `n < len`, `scan(b[:n])` is `Truncated`. The whole file is `None`. |
| `scan_malformed` | Bad PNG CRC, second `IHDR`, no `IDAT`, two JPEG frame headers, WebP chunk past the RIFF size, TIFF count mismatch: `Malformed`. Plain text, PDF and BigTIFF: `Unsupported`. |
| `scan_never_reads_outside` | Invert each of the first 64 bytes of every fixture, one at a time, and scan an allocation of exactly the fixture's length: every call returns. An out-of-range index or slice traps and fails the test; see the bounds rule under [Gate](#gate). |
| `plan_rows` | Lean rows, no missing or extra key |
| `truncated_is_not_success` | `decode` of a 32x24 PNG cut at 25, 50, 75, 90 percent and one byte short: `Truncated`, no native object created |
| `limits_before_native` | A valid-CRC 100000x100000 PNG header: `Too_Large`, zero native acquisitions. Each limit at the exact value passes and one below fails. |
| `output_limit_before_decode` | Output one byte under the need: `Too_Large`, no frame acquired, no allocator call |
| `pixels_match_reference` | 32x24 and 37x23 RGBA pseudo-random PNGs, alpha included: equal to `core:image/png` output premultiplied by the test, in RGBA and BGRA |
| `straight_all_alpha` | A 256x256 PNG of every (value, alpha) pair: output equals the two formulas above |
| `colour_conversion` | `gAMA` 1.0 pixels (128, 64, 200) and (10, 20, 30) give (188, 137, 229) and (56, 79, 96), from the sRGB transfer function. The same bytes with an `sRGB` chunk are unchanged. |
| `gray_and_16_bit` | Gray 0, 64, 128, 255 is exact. RGBA16 (65535, 32768, 0, 32768) gives (128, 64, 0, 128). |
| `orientation_table` | A 3x2 `ABC/DEF` TIFF for tags 1 to 8: `ABC/DEF`, `CBA/FED`, `FED/CBA`, `DEF/ABC`, `AD/BE/CF`, `DA/EB/FC`, `FC/EB/DA`, `CF/BE/AD`. `.Ignore` always gives `ABC/DEF`. |
| `orientation_jpeg` | `two.jpg` with tag 6: 8x16, top half reddish, bottom half bluish, within 3 per channel |
| `reduced_decode` | A 640x480 ramp to both `Exact{100, 75}` and `Exact{75, 100}` for all orientations: within 3 of the test's area mean. `Exact` is the displayed size, so the edge depends on the orientation; see the table below. |
| `edge_requests` | Recorded edge for 4000x3000 to 32x24 is 32; 400x100 to 100x100 is 400 by full decode; 12x16 to 120x160 is 16 by full decode |
| `fit_sizes` | 4000x3000 into 1120x1120 is 1120x840; 3x7 into 2x2 is 1x2; 5x3 into 1120x1120 is 5x3 |
| `first_frame` | GIF is white with 2 frames; `anim.webp` equals the `still.webp` formula with 2 frames; both are `Unsupported` with `.Reject` |
| `trailing_bytes` | 64 bytes after PNG, JPEG, WebP and GIF: same pixels by default, `Malformed` with `.Reject` |
| `stream_check` | A PNG with valid CRCs but one row of 24: passes with `.Framing`, `Malformed` with `.Stream`. A split `IDAT` and an Adam7 header size are accepted. |
| `format_filter` | Each type refused when absent from `formats` |
| `encode_png` | `core:image/png` reads back the exact straight input, including colour under alpha 0, for RGBA and BGRA and for a padded stride. Padding bytes of `0xEE` never appear. |
| `encode_premultiplied` | Encode then decode returns the same premultiplied bytes |
| `encode_jpeg` | `core:image/jpeg` reads a flat (200, 100, 50) image within 3 at quality 0.9, with alpha bytes 0 and `.Opaque`. Alpha other than `.Opaque`, quality 0, NaN or 1.1: `Invalid_Argument`. |
| `encode_limit` | The exact encoded length succeeds; one byte less is `Too_Large`; nothing past the limit is written |
| `cancel_everywhere` | Cancel at each stage in turn: `Cancelled`, no result, zero live objects. A cancel raised by an injected fault still returns `Cancelled`. |
| `faults_everywhere` | See below |
| `allocation_failures` | Refuse allocation 1, 2, ... until success, for decode with `.Stream` and for encode: `Out_Of_Memory`, nothing live |
| `copy_blend` | With the output prefilled with `0xAA`, half-transparent pixels are unchanged |
| `threads` | 8 threads, 20 decodes each at different orientations, without an outer pool: identical bytes, zero live objects |
| `texture_upload` | Draw the uploaded image 1:1 through `images` into a `gputest` target over opaque black: exact BGRA. A BGRA image is `Unsupported`. |

Expected values for `reduced_decode`. The recorded edge and returned frame are in stored orientation:

| `Exact` (displayed) | Orientation | Target in stored orientation | Edge | Frame |
| --- | --- | --- | --- | --- |
| 100x75 | 1 to 4 | 100x75 | 100 | 100x75 |
| 100x75 | 5 to 8 | 75x100 | 134 | 134x100 |
| 75x100 | 1 to 4 | 75x100 | 134 | 134x100 |
| 75x100 | 5 to 8 | 100x75 | 100 | 100x75 |

An implementation that forgets to swap the target for 5 to 8 fails these rows.

Fault sites, named in `hooks.odin`: `Keys`, `Data`, `Source_Options`, `Source`, `Properties`,
`Edge_Number`, `Decode_Options`, `Frame`, `Color_Space`, `Context`, `Provider`, `Image`, `Consumer`,
`Type_Name`, `Quality_Number`, `Encode_Options`, `Destination`, `Finalize`. The test loops over the
whole enum. Each site must be reached, return the error from the ownership rule, leave zero live
objects and allocations, and succeed on the next call.

### Mutation controls

Each control copies the needed packages, passes the named test unchanged, applies one edit whose
anchor must occur exactly once, and requires that test to run and fail with the needle.

| Control | Edit | Test | Needle |
| --- | --- | --- | --- |
| `multiply-blend` | `.Copy` to `.Multiply` | `copy_blend` | `copy blend` |
| `swapped-rotation` | exchange the matrices for 6 and 8 | `orientation_table` | `orientation 6` |
| `accept-truncated` | return `None` where PNG data runs out | `truncated_is_not_success` | `truncated png` |
| `late-limit` | drop the pixel limit before the source object | `limits_before_native` | `native before limit` |
| `leaked-frame` | skip one frame release | `faults_everywhere` | `live objects` |
| `linear-space` | sRGB to `CG.ColorSpaceLinearSRGB` | `colour_conversion` | `colour` |
| `missing-lean-row` | delete one row | `plan_rows` | `missing plan key` |

## Gate

```toml
[tasks."verify:image-codec"]
description = "Verify bounded image decode and encode: framing, limits, independent pixels, orientation, faults, threads, Lean rows, consumer and mutation controls"
depends = ["build:raven"]
env = { MTL_DEBUG_LAYER = "1" }
run = "python -B image_codec/check.py"
```

Also:

- append `"verify:image-codec"` to `[tasks.test]` depends;
- add `--portable image_codec/container` to the `darwin_imports.py` line in `verify:packages`;
- add these lines beside the other `production_deps` calls:

```sh
production_deps image_codec --require image_codec/container --forbid gpu --forbid metal --forbid window --forbid images --forbid ui --forbid text
production_deps image_codec/container --forbid gpu --forbid metal --forbid window --forbid images
production_deps image_codec/consumer --require image_codec --forbid gpu --forbid metal --forbid window --forbid images
production_deps image_codec/texture --require image_codec --require images --require gpu --forbid window --forbid ui --forbid text
```

`check.py` follows `region_blur/check.py`: tool versions, hygiene, Lean proof and rows, tests with
exact counts at `-o:none` and `-o:speed`, consumer, controls, unchanged sources, and a manifest under
`.raven/image-codec-check.*`. It must also:

- keep bounds checks on in every build and test, and fail if production sources under
  `image_codec/container` contain `#no_bounds_check`, `raw_data` or a multi-pointer (`[^]`). All
  scanner reads are then checked slice accesses. Do not use `-sanitize:address`: it does not link
  with the pinned Odin on macOS arm64;
- pass `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` to every `odin test` run, for leaks and bad frees;
- fail if the consumer links Metal, MetalKit, AppKit or QuartzCore according to `otool -L`;
- fail if production sources under `image_codec` contain `foreign` data declarations;
- run independent builds, tests and controls concurrently, at most 4 at a time, each with its own
  output directory and log. Run the device test alone. Aim for about a minute and report the
  measured time.

### Measured gate results (2026-12-24)

35 Lean theorems and 216 rows; 8 pure tests and 28 native tests at `-o:none` and `-o:speed`; 1 device
test in both modes (upload readback exact for premultiplied and straight); 7 of 7 mutation controls;
the consumer links no Metal, MetalKit, AppKit or QuartzCore. Two full runs took 199 s and 106 s, above the target minute. During the first, the load average was
about 34 on 10 cores and the two Lean steps took 95 s. It has not been timed on an idle machine.

## Implementation order

1. Create `image_codec/container/types.odin` from the API section. `limits_resolve` replaces zero
   fields with ceilings and rejects negative or larger values.
2. Write `plan.odin` to match `Plan.lean` case by case. Widen `u32` to `u64` before multiplying.
   `output_size(stored, orientation, size)` returns the displayed output size; swap axes for 5 to 8
   when orientation is applied.
3. Copy `Plan.lean` from the notes, write `PlanDriver.lean` and `plan_test.odin`, and make the rows
   agree before continuing.
4. Write `scan.odin`. Use `core:hash.crc32`. Bukko `image_book/container.odin:179` onward is the model for PNG,
   JPEG and WebP, with missing bytes returned as `Truncated`. Finish `scan_test.odin` first: the
   every-prefix test is the specification.
5. Port `png_stream.odin`, and write `unpremultiply_row` for one tight row.
6. Write `hooks.odin`: `Site`, `Stage`, and thread-local armed site, live count, per-site counts,
   prefill byte, barrier callback, last requested edge and last frame size. With hooks off, every
   helper must compile to nothing, as in `region_blur/hooks.odin`.
7. Write `native_darwin.odin`. Use the typed `core:sys/darwin` CoreFoundation and CoreGraphics
   bindings, including `BlendMode.Copy`, `InterpolationQuality` and `NS.scoped_autoreleasepool`.
   Declare only the missing ImageIO procedures. Look up keys with
   `posix.dlsym(transmute(posix.Symbol_Table)(~uintptr(1)), name)` (`RTLD_DEFAULT`) and dereference
   the result once. A missing key is `Native`.
8. Write `decode_darwin.odin` in the order of the check table. Share steps 1 to 10 with `probe`.
   - Source options: `ShouldCache` false. Full decode options: `ShouldCacheImmediately` true,
     `ShouldAllowFloat` false.
   - Compute the edge from stored axes and the target in stored orientation. If it equals the larger
     stored axis, use `CreateImageAtIndex` and require the stored size.
   - Otherwise request a thumbnail with `FromImageAlways` true, `WithTransform` false,
     `ShouldCacheImmediately` true and the edge. Require each returned axis to be at least
     `min(target, stored)` and at most both the stored axis and the edge.
   - Context bits: RGBA `1 | 4 << 12`; BGRA `2 | 2 << 12`. Interpolation is `None` when the frame
     already has the output size in stored orientation, else `High`.
   - Concatenate the matrix below, with `w` and `h` the output axes in stored orientation, then draw
     into `{0, 0, w, h}`.

     | Value | a, b, c, d, tx, ty | Value | a, b, c, d, tx, ty |
     | --- | --- | --- | --- |
     | 1 | 1, 0, 0, 1, 0, 0 | 5 | 0, -1, -1, 0, h, w |
     | 2 | -1, 0, 0, 1, w, 0 | 6 | 0, -1, 1, 0, 0, w |
     | 3 | -1, 0, 0, -1, w, h | 7 | 0, 1, 1, 0, 0, 0 |
     | 4 | 1, 0, 0, -1, 0, h | 8 | 0, 1, -1, 0, h, 0 |

9. Write `encode_darwin.odin`. `encode_into` validates the view with `range_ok`, wraps the pixels in a
   data provider and `CGImage`, and writes through a data consumer that refuses bytes past the limit.
   `encode` allocates a `max_bytes` buffer, calls `encode_into` and returns an exact copy.
   Image bits: RGBA uses alpha 1, 3 or 5 (premultiplied, straight, opaque) with `4 << 12`; BGRA uses
   2, 4 or 6 with `2 << 12`. The consumer callback is `"c"` and must not need a context.
10. Write `texture/upload_darwin.odin` over `images.upload_rgba8`. An empty image is `Bad_Input`.
11. Write the native tests, then the consumer. The consumer decodes a built-in PNG at full and
    reduced size, encodes PNG and JPEG, decodes both again, and prints
    `CONSUMER ok=1 code=0`. It uses only the public API.
12. Edit `mise.toml`, `tests/imports`, `ODIN-PACKAGES.md` and `README.md`. Write `check.py`.
13. Run `verify:image-codec`, `verify:packages`, `test:images` and `test:surface`. Record results and
    anything unrun in the handoff, and update the status line of this file.

If a measured fact does not reproduce, report it. Do not loosen a test to fit.

## Migration table

This slice changes no consumer. Bump the Gekko pin first. Each row can land alone.

| Consumer file | Deletes | Keeps | Tests that must still pass |
| --- | --- | --- | --- |
| Emaki `page_images/native_darwin.odin` | CF, ImageIO and CG bindings, `uti_allowed`, `cf_integer`, `open_source`, `probe_image`, native counters | `read_file` and its libc bindings | `native_test` (formats, orientations, alpha, open failures), `malformed_test`, consumer tests |
| Emaki `page_images/render_darwin.odin` | Body of `render_page` from source to conversion, `thumb_obs`, `dest_prefill` | Entry precedence, error mapping, `thumbnail` as a wrapper using `Fit` and straight RGBA | `test_render_precedence`, `threads_test`, `rich_images` `bounded_pixels` |
| Emaki `page_images/arith.odin` | `thumbnail_edge`, `thumbnail_dims_ok`, `source_admit` with their Lean parts | Target admission, capacity, words, reference counts, path key | `arith_test`, except the edge cases, which move here |
| Emaki `mac/imageio/keys.odin` | Whole file, after the last user migrates | nothing | link at `-o:speed` |
| Emaki `pdf_source/{native,render}.odin` | nothing | All of it; see gap 1 | `render_test` |
| Bukko `cover_cache/native_darwin.odin` | Bindings, `native_probe`, `native_decode`, `native_encode_png`, `Sink`, blend constant | `resize_premul`, `premultiply`, `unpremultiply` until gap 3 | `raster_test`, `store_test`, `generate_test` |
| Bukko `image_book/imageio.odin` | `decode_raw`, `orient_raster`, bindings, fault enum | `validate_bytes`, `validate_meta`, orientation reconciliation against `Info.orientation` | `native_faults_fail_closed` with Gekko errors, acceptance tests, replay |
| Bukko `image_book/container.odin` | Optionally `png_stream_check` and `png_raw_size` | Extension match, strict EXIF, single-frame rule | `png_stream_test`, `review3_test`, `review4_test` |
| Bukko `reader_capture/native.odin` | Whole file | nothing | `capture_test` pixel, limit and refusal cases. Tests of private seams move to Gekko. |
| Bukko `reader_capture/render.odin` | `orient_raster`, `oriented_*` | Facts check, crop, halving loop using `encode_into`, budgets | `verify:reader-capture` |
| Bukko `canvas_thumbs_source/convert.odin`, `document.odin` | `raster_decode` for clips and the swap after it, by asking for BGRA | `swap_red_blue` for PDF pages and books, resize | `source_test` |

Settings that preserve each consumer:

| Consumer | Options |
| --- | --- |
| Emaki decks | formats PNG, JPEG, WebP, TIFF; `Exact`; straight RGBA |
| Emaki inline | formats PNG, JPEG, WebP, GIF; encoded 16 MiB; `Fit`; output is the budget |
| cover_cache | pixels 32 Mi; `.Ignore` first, then `.Apply` as a separate, visible fix |
| image_book | axis 16384; pixels 32 Mi; output 128 MiB; `.Reject` for animation and trailing; `.Stream` |
| reader_capture | formats PNG, JPEG, WebP; axis 16384; pixels 16 Mi; `.Reject` for animation; straight RGBA |

Differences a consumer will see:

- Truncated files now fail. A JPEG without `EOI`, a PNG without `IEND` and a GIF without a trailer
  were accepted by three of the four decoders.
- `cover_cache` no longer opens types outside the five, such as BMP or HEIC. The raster core media
  types of EPUB 3 are GIF, JPEG, PNG and WebP. It also gains the 32768 axis limit.
- Emaki's `check.py` audits its native sources and test names, so it must change with that row.

## Gekko gaps

1. **Bitmap context for foreign drawing.** `pdf_source` needs a checked sRGB context over a caller's
   buffer. Suggested: `with_context(view, user, draw) -> Error` in `image_codec`.
2. **Borrowed `CGImage` from pixels.** Bukko `ocr/vision_darwin.odin:278` builds one for Vision.
   Suggested: `with_cg_image(view, user, use) -> Error`.
3. **Pixel operations.** Area averaging exists twice in Bukko (`cover_cache` premultiplied,
   `reader_capture/render.odin` alpha-weighted). In-place unpremultiply exists in Emaki `page` and
   Bukko `cover_cache`; the red and blue swap is in `canvas_thumbs_source`.

Other duplication seen between Emaki and Bukko: the ImageIO bindings, property reader, option
builder and type check are repeated in all four decoders, and the orientation map twice in Bukko.

## Left open

- Consumer migration, including Bukko's wrong blend constant.
- Resizing, colour-managed wide-gamut or HDR output, 16-bit output and animation playback.
- Metadata other than orientation and HEIC remain open. BMP and single-image AVIF are opt-in formats.
  Empty `formats` still selects the original five formats. Self-contained SVG uses
  `image_codec/svg`. Format restrictions and acceptance coverage are tracked in [rest-gekko](rest-gekko.md).
- Reading files. Callers pass bytes and keep their own path and change checks.
- With `.Framing`, a PNG with valid CRCs but too few scanlines decodes with transparent rows and
  returns `None`. `.Stream` detects it. Similar damage inside a complete JPEG, WebP, GIF or TIFF is
  reported only if ImageIO reports it.
- A corrupt PNG length field that points past the end is reported as `Truncated`.
- Intel Macs are not checked.

## Design evidence

Scratch probes ran on macOS (Darwin 25.5, arm64) with Odin `dev-2026-12`. Sources are in `probes/`
in the notes directory. They are not acceptance results.

| Question | Result |
| --- | --- |
| Does any ImageIO signal detect truncation? | No. Final incremental sources also report 0 for cut PNG, JPEG and WebP. |
| Does ImageIO name garbage? | 200 counting bytes were reported as a TGA with status 0 and no size. |
| Invalid orientation 0 or 9 | Reported as 1. |
| Orientation by drawing transform | 0 wrong bytes for values 1 to 8 at 3x2, 37x23 and 4000x3000 |
| Orientation with a reduced decode | At most 1.72 per channel from the area mean, 640x480 PNG and TIFF ramps to displayed 100x75 and 75x100, orientations 1 to 8. Edges and frames match the `reduced_decode` table (`probes/reduced`). |
| `-sanitize:address` with the pinned Odin | Link failure: undefined `___asan_version_mismatch_check_v8` |
| Bounds checks in `contextless` procedures | An index or slice one past the end fails the test with `Unhandled_Trap` at `-o:none` and `-o:speed` (`probes/bounds`) |
| Multiply instead of copy over `0xAA` | Differs wherever alpha is below 255 |
| Duplicate key globals | Link at `-o:none`, link failure at `-o:speed` |
| Keys through `dlsym` | Same pointer as the linked global |
| Straight PNG encode | Exact round trip; premultiplied values match `(c * a + 127) / 255` |
| JPEG from straight alpha 0 | ImageIO composited it to white, hence the `.Opaque` rule |
| 8 threads, 20 reduced decodes each | Identical bytes |
| `core:image/png` | Rejects the short stream, bad CRC and cut file that ImageIO accepts |
| Lean `Plan.lean` | Compiles with warnings as errors |
