#+build darwin
#+test
package gekko_text

// CPU-side layout and raster tests: they need Core Text and Core Graphics (installed
// with macOS) but no GPU. Allocation behavior is checked with a tracking allocator and
// a failing allocator.

import "base:runtime"
import "core:mem"
import "core:testing"
import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

@(private = "file")
LINES := [?]string {
	"",
	"Hello world",
	"a😀b",
	"𠮷野 Lean",
	"野球 日本語",
	"é x", // decomposed accent
	"🇯🇵🇺🇸",
	"👍🏽 👨‍👩‍👧",
	"1️⃣",
	"office ffi fl",
	"trailing   ",
	"שלום עולם", // pure RTL
	"abc שלום def", // mixed Hebrew/Latin
	"مرحبا abc", // Arabic with Latin
}

@(private = "file")
make_line :: proc(t: ^testing.T, line: ^Line, text: string, family := "", size := 16.0) -> bool {
	err := line_init(line, text, family, size)
	return testing.expectf(t, err == .None, "line_init(%q): %v", text, err)
}

@(test)
line_basic_metrics :: proc(t: ^testing.T) {
	line: Line
	if !make_line(t, &line, "Hello world") {
		return
	}
	defer line_destroy(&line)
	m := line_metrics(&line)
	testing.expect(t, m.advance > 0)
	testing.expect(t, m.ascent > 0)
	testing.expect(t, m.descent > 0)
	testing.expect(t, m.leading >= 0)
	testing.expect(t, m.trailing_whitespace == 0)
	testing.expect(t, abs(m.height - (m.ascent + m.descent + max(0, m.leading))) < 1e-9)
	testing.expect(t, len(line.family) > 0, "resolved family is reported")
	testing.expect_value(t, line.size, 16.0)
}

@(test)
line_metrics_scale_with_size :: proc(t: ^testing.T) {
	a, b: Line
	if !make_line(t, &a, "Hamburgefonstiv", "", 12) {
		return
	}
	defer line_destroy(&a)
	if !make_line(t, &b, "Hamburgefonstiv", "", 24) {
		return
	}
	defer line_destroy(&b)
	ratio := b.metrics.advance / a.metrics.advance
	testing.expectf(t, ratio > 1.8 && ratio < 2.2, "advance ratio %v", ratio)
	testing.expect(t, b.metrics.ascent > a.metrics.ascent)
	testing.expect(t, b.metrics.descent > a.metrics.descent)
}

@(test)
line_trailing_whitespace_counts :: proc(t: ^testing.T) {
	a, b: Line
	if !make_line(t, &a, "ab") {return}
	defer line_destroy(&a)
	if !make_line(t, &b, "ab    ") {return}
	defer line_destroy(&b)
	testing.expect(t, b.metrics.advance > a.metrics.advance, "advance includes trailing spaces")
	testing.expect(t, b.metrics.trailing_whitespace > 0)
	testing.expect(t, b.metrics.trailing_whitespace <= b.metrics.advance)
}

@(test)
line_empty_text :: proc(t: ^testing.T) {
	line: Line
	if !make_line(t, &line, "") {return}
	defer line_destroy(&line)
	m := line_metrics(&line)
	testing.expect_value(t, m.advance, 0.0)
	testing.expect(t, m.ascent > 0 && m.descent > 0)
	testing.expect_value(t, len(line_stops(&line)), 1)
	c, err := hit_test(&line, 12.5)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, c.byte_offset, 0)
	testing.expect_value(t, c.x, 0.0)
	c, err = caret_at(&line, 100, .Secondary)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, c.utf16_offset, 0)
}

@(test)
line_family_substitution :: proc(t: ^testing.T) {
	a, b: Line
	if !make_line(t, &a, "Hello", "Helvetica", 14) {return}
	defer line_destroy(&a)
	testing.expect(t, len(a.family) > 0)
	// An unknown family still shapes; the resolved family is observable and differs.
	if !make_line(t, &b, "Hello", "No Such Family 7f3a", 14) {return}
	defer line_destroy(&b)
	testing.expect(t, len(b.family) > 0)
	testing.expect(t, b.family != "No Such Family 7f3a", "native substitution is reported")
	testing.expect(t, b.metrics.advance > 0)
}

@(test)
line_input_validation :: proc(t: ^testing.T) {
	line: Line
	testing.expect_value(t, line_init(&line, "a\nb", "", 14), Error.Hard_Break)
	testing.expect_value(t, line_init(&line, "a\xffb", "", 14), Error.Invalid_UTF8)
	testing.expect_value(t, line_init(&line, "a", "bad\xc0\x80family", 14), Error.Invalid_UTF8)
	testing.expect_value(t, line_init(&line, "a", "", 0), Error.Bad_Size)
	testing.expect_value(t, line_init(&line, "a", "", -3), Error.Bad_Size)
	testing.expect_value(t, line_init(&line, "a", "", f64(0h7FF8000000000000)), Error.Bad_Size) // NaN
	testing.expect_value(t, line_init(&line, "a", "", f64(0h7FF0000000000000)), Error.Bad_Size) // +Inf
	testing.expect(t, !line.ready)
	// Embedded NUL and an encoded U+FFFD are accepted.
	if make_line(t, &line, "a\x00b\xef\xbf\xbd") {
		testing.expect_value(t, byte_to_utf16(&line, 100), 4)
		line_destroy(&line)
	}
}

@(test)
line_conversions_use_line_table :: proc(t: ^testing.T) {
	line: Line
	if !make_line(t, &line, "𠮷野 Lean") {return}
	defer line_destroy(&line)
	testing.expect_value(t, byte_to_utf16(&line, 8), 4)
	testing.expect_value(t, utf16_to_byte(&line, 4), 8)
	testing.expect_value(t, byte_to_utf16(&line, 2), 0) // inside the first scalar
	testing.expect_value(t, utf16_to_byte(&line, 1), 0) // inside the surrogate pair
	testing.expect_value(t, byte_to_utf16(&line, -5), 0)
	testing.expect_value(t, utf16_to_byte(&line, 999), len("𠮷野 Lean"))
}

@(private = "file")
check_stops_are_safe :: proc(t: ^testing.T, line: ^Line) {
	stops := line_stops(line)
	if !testing.expectf(t, len(stops) >= 1, "%q has no stops", line.text) {
		return
	}
	testing.expect_value(t, stops[0].byte_offset, 0)
	testing.expect_value(t, stops[len(stops) - 1].byte_offset, len(line.text))
	for s, i in stops {
		testing.expectf(t, finite(s.primary) && finite(s.secondary), "%q stop %d not finite", line.text, i)
		// Every stop is a scalar start in both coordinate systems.
		testing.expect_value(t, utf16_to_byte(line, s.utf16_offset), s.byte_offset)
		testing.expect_value(t, byte_to_utf16(line, s.byte_offset), s.utf16_offset)
		if i > 0 {
			testing.expect(t, s.byte_offset > stops[i - 1].byte_offset)
			testing.expect(t, s.utf16_offset > stops[i - 1].utf16_offset)
		}
	}
}

@(test)
caret_stops_never_split_clusters :: proc(t: ^testing.T) {
	for s in LINES {
		line: Line
		if !make_line(t, &line, s) {continue}
		defer line_destroy(&line)
		check_stops_are_safe(t, &line)
	}

	line: Line
	if !make_line(t, &line, "a😀b") {return}
	defer line_destroy(&line)
	// Offsets inside the emoji floor to the start of the emoji; there is no stop between
	// its surrogates.
	for b in 1 ..= 4 {
		c, err := caret_at(&line, b)
		testing.expect_value(t, err, Error.None)
		want := 1 if b < 5 else 5
		testing.expectf(t, c.byte_offset == want, "caret_at(%d) -> %d want %d", b, c.byte_offset, want)
	}
	c, _ := caret_at(&line, 5)
	testing.expect_value(t, c.byte_offset, 5)
	testing.expect_value(t, c.utf16_offset, 3)
	c, _ = caret_at(&line, 1000)
	testing.expect_value(t, c.byte_offset, 6)
	c, _ = caret_at(&line, -1000)
	testing.expect_value(t, c.byte_offset, 0)
	testing.expect_value(t, c.x, 0.0)

	// Combining mark and flags stay together.
	acc: Line
	if !make_line(t, &acc, "éx") {return}
	defer line_destroy(&acc)
	c, _ = caret_at(&acc, 1)
	testing.expect_value(t, c.byte_offset, 0)
	c, _ = caret_at(&acc, 3)
	testing.expect_value(t, c.byte_offset, 3)
}

@(test)
caret_x_is_monotone_for_ltr :: proc(t: ^testing.T) {
	line: Line
	if !make_line(t, &line, "Hello world") {return}
	defer line_destroy(&line)
	prev := -1.0
	for s in line_stops(&line) {
		testing.expect(t, s.primary >= prev - 1e-6)
		prev = s.primary
	}
	end, _ := caret_at(&line, len(line.text))
	testing.expect(t, abs(end.x - line.metrics.advance) < 0.01, "end caret sits at the advance")
}

// Independent nearest-stop distance computed straight from Core Text.
@(private = "file")
nearest_distance :: proc(line: ^Line, x: f64) -> f64 {
	best := 1.0e300
	for s in line_stops(line) {
		secondary: CG.Float
		primary := CT.LineGetOffsetForStringIndex(line.ct_line, CF.Index(s.utf16_offset), &secondary)
		best = min(best, abs(f64(primary) - x), abs(f64(secondary) - x))
	}
	return best
}

@(test)
hit_test_returns_legal_nearest_stop :: proc(t: ^testing.T) {
	for s in LINES {
		line: Line
		if !make_line(t, &line, s) {continue}
		defer line_destroy(&line)
		if len(s) == 0 {continue}
		lo := -20.0
		hi := line.metrics.advance + 20
		step := 0.37
		bad := 0
		for x := lo; x <= hi; x += step {
			c, err := hit_test(&line, x)
			if err != .None {
				testing.expectf(t, false, "%q hit_test(%v): %v", s, x, err)
				break
			}
			// Legal: a scalar start in both systems, and a known stop position.
			if utf16_to_byte(&line, c.utf16_offset) != c.byte_offset || byte_to_utf16(&line, c.byte_offset) != c.utf16_offset {
				bad += 1
			}
			// Nearest: within tolerance of the true nearest candidate, with the target
			// clamped to the visual extent of the line.
			stops := line_stops(&line)
			lo_pos, hi_pos := 1.0e300, -1.0e300
			for st in stops {
				lo_pos = min(lo_pos, st.primary, st.secondary)
				hi_pos = max(hi_pos, st.primary, st.secondary)
			}
			target := clamp(x, lo_pos, hi_pos)
			want := nearest_distance(&line, target)
			if abs(abs(c.x - target) - want) > 1e-6 {
				bad += 1
			}
			if bad > 3 {
				break
			}
		}
		testing.expectf(t, bad == 0, "%q: %d illegal or non-nearest hits", s, bad)
	}
}

@(test)
hit_test_outside_picks_extremes_and_rejects_nonfinite :: proc(t: ^testing.T) {
	line: Line
	if !make_line(t, &line, "Hello") {return}
	defer line_destroy(&line)
	c, err := hit_test(&line, -1000)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, c.byte_offset, 0)
	c, err = hit_test(&line, 1000)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, c.byte_offset, 5)

	_, err = hit_test(&line, f64(0h7FF8000000000000))
	testing.expect_value(t, err, Error.Bad_Input)
	_, err = hit_test(&line, f64(0h7FF0000000000000))
	testing.expect_value(t, err, Error.Bad_Input)
	_, err = hit_test(&line, f64(0hFFF0000000000000))
	testing.expect_value(t, err, Error.Bad_Input)
}

@(test)
hit_test_on_stop_positions_round_trips_visually :: proc(t: ^testing.T) {
	for s in LINES {
		line: Line
		if !make_line(t, &line, s) {continue}
		defer line_destroy(&line)
		for st in line_stops(&line) {
			c, err := hit_test(&line, st.primary)
			testing.expect_value(t, err, Error.None)
			// Coincident stops may differ in index, but the position must round trip.
			testing.expectf(t, abs(c.x - st.primary) < 1e-6, "%q: x %v -> %v", s, st.primary, c.x)
			if st.has_secondary {
				c, err = hit_test(&line, st.secondary)
				testing.expect_value(t, err, Error.None)
				testing.expectf(t, abs(c.x - st.secondary) < 1e-6, "%q: secondary %v -> %v", s, st.secondary, c.x)
				a, _ := caret_at(&line, st.byte_offset, .Secondary)
				testing.expect_value(t, a.affinity, Affinity.Secondary)
				testing.expect(t, abs(a.x - st.secondary) < 1e-9)
			}
		}
	}
}

@(test)
bidi_lines_report_finite_secondary_positions :: proc(t: ^testing.T) {
	line: Line
	if !make_line(t, &line, "abc שלום def") {return}
	defer line_destroy(&line)
	check_stops_are_safe(t, &line)
	// Logical order need not be monotone on screen; every position stays on the line.
	for s in line_stops(&line) {
		testing.expect(t, s.primary >= -1e-6 && s.primary <= line.metrics.advance + 1e-6)
		testing.expect(t, s.secondary >= -1e-6 && s.secondary <= line.metrics.advance + 1e-6)
	}
}

// ---------------------------------------------------------------------------------
// Raster

@(private = "file")
bm_alpha :: proc(bm: ^Bitmap, x, y: int) -> int {
	return int(bm.pixels[y * bm.stride + 4 * x + 3])
}

// Rows [y0, y1) contain any nonzero alpha.
@(private = "file")
ink_rows :: proc(bm: ^Bitmap, y0, y1: int) -> int {
	n := 0
	for y in max(y0, 0) ..< min(y1, bm.height) {
		for x in 0 ..< bm.width {
			if bm_alpha(bm, x, y) > 0 {n += 1}
		}
	}
	return n
}

@(test)
raster_premultiplied_padded_and_placed :: proc(t: ^testing.T) {
	line: Line
	if !make_line(t, &line, "Fg", "", 24) {return}
	defer line_destroy(&line)
	bm: Bitmap
	err := rasterize(&bm, &line, {1, 0.5, 0.25, 0.5}, {2, 2})
	if !testing.expectf(t, err == .None, "rasterize: %v", err) {return}
	defer bitmap_destroy(&bm)
	testing.expect(t, bm.width > 0 && bm.height > 0)
	testing.expect_value(t, bm.stride, bm.width * 4)
	testing.expect_value(t, len(bm.pixels), bm.stride * bm.height)
	testing.expect(t, bm.top < 0, "bitmap starts above the baseline")

	max_a := 0
	for y in 0 ..< bm.height {
		for x in 0 ..< bm.width {
			o := y * bm.stride + 4 * x
			b, g, r, a := int(bm.pixels[o]), int(bm.pixels[o + 1]), int(bm.pixels[o + 2]), int(bm.pixels[o + 3])
			if r > a || g > a || b > a {
				testing.expectf(t, false, "pixel (%d,%d) not premultiplied: %d %d %d %d", x, y, b, g, r, a)
				return
			}
			max_a = max(max_a, a)
		}
	}
	testing.expect(t, max_a > 0, "line has ink")
	testing.expect(t, max_a <= 130, "half opacity caps alpha")
	// Transparent one-pixel padding on every edge.
	for x in 0 ..< bm.width {
		testing.expect_value(t, bm_alpha(&bm, x, 0), 0)
		testing.expect_value(t, bm_alpha(&bm, x, bm.height - 1), 0)
	}
	for y in 0 ..< bm.height {
		testing.expect_value(t, bm_alpha(&bm, 0, y), 0)
		testing.expect_value(t, bm_alpha(&bm, bm.width - 1, y), 0)
	}
	// Scale metadata is retained and the pixel extent follows it.
	testing.expect_value(t, bm.scale, [2]f64{2, 2})
	one: Bitmap
	testing.expect_value(t, rasterize(&one, &line, {1, 0, 0, 1}, {1, 1}), Error.None)
	defer bitmap_destroy(&one)
	testing.expect(t, abs(f64(bm.width) / f64(one.width) - 2) < 0.4)
	testing.expect(t, abs(f64(bm.height) / f64(one.height) - 2) < 0.4)
}

@(test)
raster_baseline_orientation_uses_descender :: proc(t: ^testing.T) {
	// "T" has no descender; "g" does. The baseline sits at row -top from the top.
	cap, desc: Line
	if !make_line(t, &cap, "T", "Helvetica", 40) {return}
	defer line_destroy(&cap)
	if !make_line(t, &desc, "g", "Helvetica", 40) {return}
	defer line_destroy(&desc)
	a, b: Bitmap
	testing.expect_value(t, rasterize(&a, &cap, {0, 0, 0, 1}, {1, 1}), Error.None)
	defer bitmap_destroy(&a)
	testing.expect_value(t, rasterize(&b, &desc, {0, 0, 0, 1}, {1, 1}), Error.None)
	defer bitmap_destroy(&b)

	base_a := -a.top
	base_b := -b.top
	above_a := ink_rows(&a, 0, base_a - 1)
	below_a := ink_rows(&a, base_a + 2, a.height)
	testing.expect(t, above_a > 0, "T has ink above the baseline")
	testing.expect_value(t, below_a, 0)
	above_b := ink_rows(&b, 0, base_b - 1)
	below_b := ink_rows(&b, base_b + 2, b.height)
	testing.expect(t, above_b > 0, "g bowl is above the baseline")
	testing.expect(t, below_b > 0, "g descender is below the baseline")
}

@(test)
raster_empty_and_zero_opacity :: proc(t: ^testing.T) {
	empty, full: Line
	if !make_line(t, &empty, "") {return}
	defer line_destroy(&empty)
	if !make_line(t, &full, "Hi") {return}
	defer line_destroy(&full)

	bm: Bitmap
	testing.expect_value(t, rasterize(&bm, &empty, {0, 0, 0, 1}, {2, 2}), Error.None)
	testing.expect(t, bitmap_empty(&bm))
	bitmap_destroy(&bm)
	testing.expect_value(t, rasterize(&bm, &full, {0, 0, 0, 0}, {2, 2}), Error.None)
	testing.expect(t, bitmap_empty(&bm), "zero opacity draws nothing")
	bitmap_destroy(&bm)

	// Whitespace only: no ink, but a transparent box covering the typographic extent.
	sp: Line
	if !make_line(t, &sp, "   ") {return}
	defer line_destroy(&sp)
	testing.expect_value(t, rasterize(&bm, &sp, {0, 0, 0, 1}, {1, 1}), Error.None)
	testing.expect(t, !bitmap_empty(&bm))
	testing.expect_value(t, ink_rows(&bm, 0, bm.height), 0)
	bitmap_destroy(&bm)
}

@(test)
raster_rejects_bad_arguments :: proc(t: ^testing.T) {
	line: Line
	if !make_line(t, &line, "Hi") {return}
	defer line_destroy(&line)
	nan := f64(0h7FF8000000000000)
	bm: Bitmap
	testing.expect_value(t, rasterize(&bm, &line, {0, 0, 0, 1}, {0, 1}), Error.Bad_Input)
	testing.expect_value(t, rasterize(&bm, &line, {0, 0, 0, 1}, {1, nan}), Error.Bad_Input)
	testing.expect_value(t, rasterize(&bm, &line, {0, 0, 0, 1}, {-2, 2}), Error.Bad_Input)
	testing.expect_value(t, rasterize(&bm, &line, {2, 0, 0, 1}, {1, 1}), Error.Bad_Input)
	testing.expect_value(t, rasterize(&bm, &line, {0, 0, 0, f32(nan)}, {1, 1}), Error.Bad_Input)
	unready: Line
	testing.expect_value(t, rasterize(&bm, &unready, {0, 0, 0, 1}, {1, 1}), Error.Not_Ready)
}

@(test)
raster_color_glyphs_keep_color_and_opacity :: proc(t: ^testing.T) {
	line: Line
	if !make_line(t, &line, "😀", "", 32) {return}
	defer line_destroy(&line)
	full, half: Bitmap
	testing.expect_value(t, rasterize(&full, &line, {0, 0, 0, 1}, {1, 1}), Error.None)
	defer bitmap_destroy(&full)
	testing.expect_value(t, rasterize(&half, &line, {0, 0, 0, 0.5}, {1, 1}), Error.None)
	defer bitmap_destroy(&half)
	if !testing.expect_value(t, half.width, full.width) {return}
	// Color emoji have non-gray pixels even though the foreground is black.
	colored := false
	max_full, max_half := 0, 0
	for y in 0 ..< full.height {
		for x in 0 ..< full.width {
			o := y * full.stride + 4 * x
			b, g, r, a := int(full.pixels[o]), int(full.pixels[o + 1]), int(full.pixels[o + 2]), int(full.pixels[o + 3])
			if a > 200 && (abs(r - g) > 20 || abs(g - b) > 20) {colored = true}
			max_full = max(max_full, a)
			max_half = max(max_half, int(half.pixels[o + 3]))
			if int(half.pixels[o]) > int(half.pixels[o + 3]) {
				testing.expectf(t, false, "half-opacity pixel (%d,%d) not premultiplied", x, y)
				return
			}
		}
	}
	testing.expect(t, colored, "native color emoji preserved")
	testing.expect(t, abs(max_half * 2 - max_full) <= 3, "opacity applied once to all channels")
}

// ---------------------------------------------------------------------------------
// Ownership and failure paths

@(test)
repeated_teardown_leaves_no_allocations :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	for i in 0 ..< 20 {
		line: Line
		err := line_init(&line, "a😀b שלום 野球", "", 14 + f64(i % 3), alloc)
		if !testing.expect_value(t, err, Error.None) {return}
		bm: Bitmap
		testing.expect_value(t, rasterize(&bm, &line, {0, 0, 0, 1}, {2, 2}, alloc), Error.None)
		bitmap_destroy(&bm)
		line_destroy(&line)
		testing.expect(t, !line.ready)
		line_destroy(&line) // double destroy of a reset record is harmless
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(private = "file")
Fail_Alloc :: struct {
	backing:   runtime.Allocator,
	remaining: int,
}

@(private = "file")
fail_alloc_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	f := (^Fail_Alloc)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.remaining <= 0 {
			return nil, .Out_Of_Memory
		}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
failed_allocations_unwind_cleanly :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	succeeded := false
	for limit in 0 ..< 64 {
		fa := Fail_Alloc {
			backing   = mem.tracking_allocator(&track),
			remaining = limit,
		}
		alloc := runtime.Allocator {
			procedure = fail_alloc_proc,
			data      = &fa,
		}
		line: Line
		err := line_init(&line, "a😀b שלום", "", 14, alloc)
		if err == .None {
			bm: Bitmap
			rerr := rasterize(&bm, &line, {0, 0, 0, 1}, {2, 2}, alloc)
			testing.expect(t, rerr == .None || rerr == .Allocation)
			bitmap_destroy(&bm)
			line_destroy(&line)
			succeeded = true
		} else {
			testing.expectf(t, err == .Allocation, "limit %d: %v", limit, err)
			testing.expect(t, !line.ready)
			testing.expect(t, line.stops == nil && line.table.bytes == nil)
		}
		testing.expectf(t, len(track.allocation_map) == 0, "limit %d leaked %d allocations", limit, len(track.allocation_map))
		if succeeded {break}
	}
	testing.expect(t, succeeded, "init eventually succeeds when allocations are allowed")
}
