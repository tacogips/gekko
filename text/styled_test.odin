#+build darwin
#+test
package gekko_text

// Tests for rasterize_styled: compatibility, per-region colors against uniform
// references, shaping preservation, the byte-to-style mapping against a linear oracle,
// adversarial input, ownership, bounded work and real offscreen Metal compositing.

import "base:runtime"
import "core:math"
import "core:strings"
import "core:testing"
import metal "../metal"
import CF "core:sys/darwin/CoreFoundation"
import CT "core:sys/darwin/CoreText"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

@(private = "file")
S_RED :: [4]f32{1, 0, 0, 1}
@(private = "file")
S_GREEN :: [4]f32{0, 1, 0, 1}
@(private = "file")
S_BLUE :: [4]f32{0, 0, 1, 1}
@(private = "file")
S_YELLOW :: [4]f32{1, 1, 0, 1}
@(private = "file")
S_BLACK :: [4]f32{0, 0, 0, 1}
@(private = "file")
S_CLEAR :: [4]f32{0, 0, 0, 0}

// ---------------------------------------------------------------------------------
// Helpers

@(private = "file")
styled_zero :: proc(bm: ^Bitmap) -> bool {
	return bm.pixels == nil && bm.width == 0 && bm.height == 0 && bm.stride == 0 && bm.left == 0 && bm.top == 0 && bm.scale == [2]f64{}
}

@(private = "file")
styled_same_geometry :: proc(a, b: ^Bitmap) -> bool {
	return a.width == b.width && a.height == b.height && a.stride == b.stride && a.left == b.left && a.top == b.top && a.scale == b.scale
}

@(private = "file")
styled_bitmaps_equal :: proc(a, b: ^Bitmap) -> bool {
	if !styled_same_geometry(a, b) || len(a.pixels) != len(b.pixels) {
		return false
	}
	for i in 0 ..< len(a.pixels) {
		if a.pixels[i] != b.pixels[i] {
			return false
		}
	}
	return true
}

@(private = "file")
styled_premultiplied :: proc(bm: ^Bitmap) -> bool {
	for y in 0 ..< bm.height {
		for x in 0 ..< bm.width {
			o := y * bm.stride + 4 * x
			a := bm.pixels[o + 3]
			if bm.pixels[o] > a || bm.pixels[o + 1] > a || bm.pixels[o + 2] > a {
				return false
			}
		}
	}
	return true
}

@(private = "file")
styled_alpha :: proc(bm: ^Bitmap, x, y: int) -> int {
	return int(bm.pixels[y * bm.stride + 4 * x + 3])
}

// Runs of one color per stop interval, cycling through `palette`. Every `skip_every`th
// interval (0 = none) is left to the default.
@(private = "file")
styled_runs_from_stops :: proc(line: ^Line, palette: [][4]f32, skip_every: int) -> []Color_Run {
	out := make([dynamic]Color_Run)
	for i in 0 ..< len(line.stops) - 1 {
		if skip_every > 0 && i % skip_every == skip_every - 1 {
			continue
		}
		append(&out, Color_Run{line.stops[i].byte_offset, line.stops[i + 1].byte_offset, palette[i % len(palette)]})
	}
	return out[:]
}

@(private = "file")
styled_line :: proc(t: ^testing.T, line: ^Line, text: string, size: f64 = 24) -> bool {
	err := line_init(line, text, "", size)
	return testing.expectf(t, err == .None, "line_init(%q): %v", text, err)
}

// Device column of stop k (bitmap coordinates).
@(private = "file")
styled_stop_px :: proc(line: ^Line, bm: ^Bitmap, scale: f64, k: int) -> int {
	return int(math.floor(line.stops[k].primary * scale)) - bm.left
}

// ---------------------------------------------------------------------------------
// Compatibility

@(test)
styled_matches_rasterize_when_uniform :: proc(t: ^testing.T) {
	texts := [?]string{"Hello world", "  spaced  ", "a\x00b", "日本語 Ab", "trailing   ", ""}
	scales := [?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}
	dflt := [4]f32{0.2, 0.4, 0.6, 0.75}
	for text in texts {
		line: Line
		if !styled_line(t, &line, text) {continue}
		defer line_destroy(&line)
		n := len(text)
		for scale in scales {
			base: Bitmap
			defer bitmap_destroy(&base)
			if !testing.expect_value(t, rasterize(&base, &line, dflt, scale), Error.None) {continue}

			cases := [?][]Color_Run{nil, {}, {{0, n, dflt}}}
			for runs, ci in cases {
				if n == 0 && ci == 2 {continue}
				got: Bitmap
				defer bitmap_destroy(&got)
				err := rasterize_styled(&got, &line, dflt, runs, scale)
				testing.expectf(t, err == .None, "%q case %d: %v", text, ci, err)
				testing.expectf(t, styled_bitmaps_equal(&base, &got), "%q case %d scale %v differs from rasterize", text, ci, scale)
			}
			if n > 1 {
				// Two adjacent identical colors across the whole line, and a whole-line
				// override, equal the ordinary uniform rasterization in that color.
				mid := line.table.bytes[1]
				adj := [?]Color_Run{{0, mid, S_BLUE}, {mid, n, S_BLUE}}
				ref: Bitmap
				defer bitmap_destroy(&ref)
				testing.expect_value(t, rasterize(&ref, &line, S_BLUE, scale), Error.None)
				got: Bitmap
				defer bitmap_destroy(&got)
				err := rasterize_styled(&got, &line, dflt, adj[:], scale)
				testing.expectf(t, err == .None && styled_bitmaps_equal(&ref, &got), "%q adjacent identical colors: %v", text, err)
			}
		}
	}
}

@(test)
styled_transparent_everywhere_is_empty :: proc(t: ^testing.T) {
	line: Line
	if !styled_line(t, &line, "abc def") {return}
	defer line_destroy(&line)
	runs := [?]Color_Run{{0, 3, {1, 0, 0, 0}}, {4, 7, {0, 1, 0, 0}}}
	bm: Bitmap
	defer bitmap_destroy(&bm)
	err := rasterize_styled(&bm, &line, {0, 0, 1, 0}, runs[:], {2, 2})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, bitmap_empty(&bm), "empty bitmap")
	testing.expect_value(t, bm.scale, [2]f64{2, 2})
	testing.expect(t, bm.pixels == nil, "no pixels")
}

// ---------------------------------------------------------------------------------
// Color and coverage

@(test)
styled_colors_match_uniform_references :: proc(t: ^testing.T) {
	// Glyphs at scalars 0, 4 and 8 are far apart, so their ink never overlaps.
	text := "T   L   7"
	line: Line
	if !styled_line(t, &line, text, 28) {return}
	defer line_destroy(&line)
	if !testing.expect_value(t, len(line.stops), 10) {return}

	scales := [?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}
	for scale in scales {
		base, ref_r, ref_b, ref_g, got: Bitmap
		defer bitmap_destroy(&base)
		defer bitmap_destroy(&ref_r)
		defer bitmap_destroy(&ref_b)
		defer bitmap_destroy(&ref_g)
		defer bitmap_destroy(&got)
		testing.expect_value(t, rasterize(&base, &line, S_YELLOW, scale), Error.None)
		testing.expect_value(t, rasterize(&ref_r, &line, S_RED, scale), Error.None)
		testing.expect_value(t, rasterize(&ref_b, &line, S_BLUE, scale), Error.None)
		testing.expect_value(t, rasterize(&ref_g, &line, S_GREEN, scale), Error.None)

		runs := [?]Color_Run{{0, 1, S_RED}, {4, 5, S_BLUE}, {8, 9, S_GREEN}}
		err := rasterize_styled(&got, &line, S_YELLOW, runs[:], scale)
		if !testing.expect_value(t, err, Error.None) {continue}
		testing.expect(t, styled_same_geometry(&base, &got), "same geometry as the full-line raster")
		testing.expect(t, styled_premultiplied(&got), "premultiplied")

		// Full-opacity masks are exact.
		for y in 0 ..< got.height {
			for x in 0 ..< got.width {
				if styled_alpha(&got, x, y) != styled_alpha(&base, x, y) {
					testing.expectf(t, false, "scale %v alpha differs at (%d,%d)", scale, x, y)
					return
				}
			}
		}

		// Zones split at the middle of the spaces; each equals its uniform reference.
		z1 := styled_stop_px(&line, &got, scale.x, 2)
		z2 := styled_stop_px(&line, &got, scale.x, 3)
		z3 := styled_stop_px(&line, &got, scale.x, 6)
		z4 := styled_stop_px(&line, &got, scale.x, 7)
		zones := [?]struct {
			x0, x1: int,
			ref:    ^Bitmap,
		}{{0, z1, &ref_r}, {z2, z3, &ref_b}, {z4, got.width, &ref_g}}
		for zone, zi in zones {
			bad := 0
			for y in 0 ..< got.height {
				for x in zone.x0 ..< zone.x1 {
					o := y * got.stride + 4 * x
					for c in 0 ..< 4 {
						if got.pixels[o + c] != zone.ref.pixels[o + c] {
							bad += 1
							break
						}
					}
				}
			}
			testing.expectf(t, bad == 0, "scale %v zone %d: %d pixels differ from the uniform reference", scale, zi, bad)
		}
		for x in z1 ..< z2 {
			for y in 0 ..< got.height {
				if styled_alpha(&got, x, y) != 0 {
					testing.expectf(t, false, "ink in the gap at (%d,%d)", x, y)
					return
				}
			}
		}
	}
}

@(test)
styled_transparent_overrides_and_zero_default :: proc(t: ^testing.T) {
	text := "T   L   7"
	line: Line
	if !styled_line(t, &line, text, 28) {return}
	defer line_destroy(&line)
	scale := [2]f64{2, 2}
	base, ref_b, got: Bitmap
	defer bitmap_destroy(&base)
	defer bitmap_destroy(&ref_b)
	defer bitmap_destroy(&got)
	testing.expect_value(t, rasterize(&base, &line, S_BLACK, scale), Error.None)
	testing.expect_value(t, rasterize(&ref_b, &line, S_BLUE, scale), Error.None)

	// Transparent default: only the blue run shows, and the bitmap keeps full geometry.
	runs := [?]Color_Run{{4, 5, S_BLUE}}
	testing.expect_value(t, rasterize_styled(&got, &line, S_CLEAR, runs[:], scale), Error.None)
	testing.expect(t, styled_same_geometry(&base, &got), "geometry is not cropped to visible colors")
	z1 := styled_stop_px(&line, &got, scale.x, 3)
	z2 := styled_stop_px(&line, &got, scale.x, 6)
	ink_l, ink_other := 0, 0
	for y in 0 ..< got.height {
		for x in 0 ..< got.width {
			o := y * got.stride + 4 * x
			if x >= z1 && x < z2 {
				for c in 0 ..< 4 {
					if got.pixels[o + c] != ref_b.pixels[o + c] {
						testing.expectf(t, false, "blue region differs at (%d,%d)", x, y)
						return
					}
				}
				if got.pixels[o + 3] > 0 {ink_l += 1}
			} else if got.pixels[o + 3] > 0 {
				ink_other += 1
			}
		}
	}
	testing.expect(t, ink_l > 0 && ink_other == 0, "only the override is visible")

	// Transparent override hides ink in its own region only.
	bitmap_destroy(&got)
	hide := [?]Color_Run{{4, 5, S_CLEAR}}
	testing.expect_value(t, rasterize_styled(&got, &line, S_BLACK, hide[:], scale), Error.None)
	for y in 0 ..< got.height {
		for x in 0 ..< got.width {
			o := y * got.stride + 4 * x
			inside := x >= z1 && x < z2
			for c in 0 ..< 4 {
				want := byte(0) if inside else base.pixels[o + c]
				if got.pixels[o + c] != want {
					testing.expectf(t, false, "hide override differs at (%d,%d)", x, y)
					return
				}
			}
		}
	}
}

@(test)
styled_opacity_common_and_varying :: proc(t: ^testing.T) {
	text := "T   L   7"
	line: Line
	if !styled_line(t, &line, text, 28) {return}
	defer line_destroy(&line)
	scale := [2]f64{2, 2}
	half_r, half_b, full_b, got: Bitmap
	defer bitmap_destroy(&half_r)
	defer bitmap_destroy(&half_b)
	defer bitmap_destroy(&full_b)
	defer bitmap_destroy(&got)
	testing.expect_value(t, rasterize(&half_r, &line, {1, 0, 0, 0.5}, scale), Error.None)
	testing.expect_value(t, rasterize(&half_b, &line, {0, 0, 1, 0.5}, scale), Error.None)
	testing.expect_value(t, rasterize(&full_b, &line, S_BLUE, scale), Error.None)

	near :: proc(a, b: ^Bitmap, x0, x1: int) -> (bad: int) {
		for y in 0 ..< a.height {
			for x in x0 ..< x1 {
				for c in 0 ..< 4 {
					d := int(a.pixels[y * a.stride + 4 * x + c]) - int(b.pixels[y * b.stride + 4 * x + c])
					if d < -2 || d > 2 {
						bad += 1
						break
					}
				}
			}
		}
		return
	}
	// Common opacity: draw opaque, multiply once.
	testing.expect_value(t, rasterize_styled(&got, &line, {1, 0, 0, 0.5}, []Color_Run{{4, 5, {0, 0, 1, 0.5}}}, scale), Error.None)
	z1 := styled_stop_px(&line, &got, scale.x, 2)
	z2 := styled_stop_px(&line, &got, scale.x, 3)
	z3 := styled_stop_px(&line, &got, scale.x, 6)
	testing.expect_value(t, near(&got, &half_r, 0, z1), 0)
	testing.expect_value(t, near(&got, &half_b, z2, z3), 0)
	testing.expect(t, styled_premultiplied(&got), "premultiplied")

	// Varying opacity: the L stays opaque while the rest is half transparent.
	bitmap_destroy(&got)
	testing.expect_value(t, rasterize_styled(&got, &line, {1, 0, 0, 0.5}, []Color_Run{{4, 5, S_BLUE}}, scale), Error.None)
	testing.expect_value(t, near(&got, &half_r, 0, z1), 0)
	testing.expect_value(t, near(&got, &full_b, z2, z3), 0)
	testing.expect(t, styled_premultiplied(&got), "premultiplied")
}

// ---------------------------------------------------------------------------------
// Shaping preservation

@(private = "file")
Snapshot :: struct {
	text:    string,
	metrics: Metrics,
	stops:   []Stop,
	hits:    [9]Caret,
}

@(private = "file")
snapshot_take :: proc(line: ^Line) -> (s: Snapshot) {
	s.text = line.text
	s.metrics = line.metrics
	s.stops = make([]Stop, len(line.stops))
	copy(s.stops, line.stops)
	for i in 0 ..< len(s.hits) {
		x := line.metrics.advance * f64(i) / f64(len(s.hits) - 1)
		c, _ := hit_test(line, x)
		s.hits[i] = c
	}
	return
}

@(private = "file")
snapshot_same :: proc(a, b: ^Snapshot) -> bool {
	if raw_data(a.text) != raw_data(b.text) || a.metrics != b.metrics || len(a.stops) != len(b.stops) {
		return false
	}
	for i in 0 ..< len(a.stops) {
		if a.stops[i] != b.stops[i] {return false}
	}
	return a.hits == b.hits
}

@(test)
styled_preserves_shaping_and_masks :: proc(t: ^testing.T) {
	texts := [?]string {
		"日本語 Latin fallback",
		"éà decomposed",
		"🇯🇵🇺🇸 flags",
		"👍🏽 skin tone",
		"👨‍👩‍👧 zwj family",
		"abc שלום def",
		"مرحبا بالعالم",
		"office fi fl ffi -> =>",
	}
	palette := [?][4]f32{S_RED, S_BLUE, S_GREEN}
	scales := [?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}
	for text in texts {
		line: Line
		if !styled_line(t, &line, text, 22) {continue}
		defer line_destroy(&line)
		runs := styled_runs_from_stops(&line, palette[:], 3)
		defer delete(runs)
		before := snapshot_take(&line)
		defer delete(before.stops)
		for scale in scales {
			base, got: Bitmap
			defer bitmap_destroy(&base)
			defer bitmap_destroy(&got)
			testing.expect_value(t, rasterize(&base, &line, S_BLACK, scale), Error.None)
			err := rasterize_styled(&got, &line, S_BLACK, runs, scale)
			if !testing.expectf(t, err == .None, "%q scale %v: %v", text, scale, err) {continue}
			testing.expectf(t, styled_same_geometry(&base, &got), "%q: geometry changed", text)
			testing.expectf(t, styled_premultiplied(&got), "%q: not premultiplied", text)
			// Per-glyph painting may differ from a single path only where antialiased
			// edges of neighbouring glyphs overlap.
			ink, off := 0, 0
			for y in 0 ..< base.height {
				for x in 0 ..< base.width {
					a, b := styled_alpha(&base, x, y), styled_alpha(&got, x, y)
					if a > 0 || b > 0 {ink += 1}
					if abs(a - b) > 48 {off += 1}
				}
			}
			testing.expectf(t, ink > 0, "%q: no ink", text)
			testing.expectf(t, off * 20 <= ink, "%q scale %v: %d of %d ink pixels differ from the unmodified mask", text, scale, off, ink)
		}
		after := snapshot_take(&line)
		defer delete(after.stops)
		testing.expectf(t, snapshot_same(&before, &after), "%q: line changed by styling", text)
	}
}

@(test)
styled_split_inside_one_native_run_keeps_origin :: proc(t: ^testing.T) {
	line: Line
	if !styled_line(t, &line, "HelloWorldHello", 24) {return}
	defer line_destroy(&line)
	scale := [2]f64{1, 1}
	ref_r, ref_b, got: Bitmap
	defer bitmap_destroy(&ref_r)
	defer bitmap_destroy(&ref_b)
	defer bitmap_destroy(&got)
	testing.expect_value(t, rasterize(&ref_r, &line, S_RED, scale), Error.None)
	testing.expect_value(t, rasterize(&ref_b, &line, S_BLUE, scale), Error.None)
	runs := [?]Color_Run{{5, 10, S_RED}}
	testing.expect_value(t, rasterize_styled(&got, &line, S_BLUE, runs[:], scale), Error.None)
	// Compare away from the two boundaries where glyph edges may overlap.
	l1 := styled_stop_px(&line, &got, 1, 5) - 4
	r0 := styled_stop_px(&line, &got, 1, 5) + 4
	l2 := styled_stop_px(&line, &got, 1, 10) - 4
	r1 := styled_stop_px(&line, &got, 1, 10) + 4
	bad := 0
	for y in 0 ..< got.height {
		for x in 0 ..< got.width {
			ref: ^Bitmap
			if x < l1 || x >= r1 {
				ref = &ref_b
			} else if x >= r0 && x < l2 {
				ref = &ref_r
			} else {
				continue // near a boundary, where neighbouring edges may overlap
			}
			for c in 0 ..< 4 {
				if got.pixels[y * got.stride + 4 * x + c] != ref.pixels[y * ref.stride + 4 * x + c] {
					bad += 1
					break
				}
			}
		}
	}
	testing.expectf(t, bad == 0, "%d pixels differ: the split changed glyph placement", bad)
}

@(test)
styled_cluster_ownership_and_mark_only_ranges :: proc(t: ^testing.T) {
	line: Line
	if !styled_line(t, &line, "éx", 40) {return}
	defer line_destroy(&line)
	testing.expect_value(t, len(line.stops), 3) // 0, 3, 4
	scale := [2]f64{2, 2}
	base, got: Bitmap
	defer bitmap_destroy(&base)
	defer bitmap_destroy(&got)
	testing.expect_value(t, rasterize(&base, &line, S_BLACK, scale), Error.None)

	// The mark alone disappears into the default (projected empty) -> uniform raster.
	mark := [?]Color_Run{{1, 3, S_RED}}
	testing.expect_value(t, rasterize_styled(&got, &line, S_BLACK, mark[:], scale), Error.None)
	testing.expect(t, styled_bitmaps_equal(&base, &got), "mark-only range has no effect")

	// A run on the base letter covers the whole cluster; the x stays default.
	bitmap_destroy(&got)
	whole := [?]Color_Run{{0, 1, S_RED}}
	testing.expect_value(t, rasterize_styled(&got, &line, S_BLUE, whole[:], scale), Error.None)
	red_seen, blue_seen := false, false
	zx := styled_stop_px(&line, &got, scale.x, 1)
	for y in 0 ..< got.height {
		for x in 0 ..< got.width {
			o := y * got.stride + 4 * x
			a := got.pixels[o + 3]
			if a < 128 {continue}
			isred := got.pixels[o + 2] > 200 && got.pixels[o] < 50
			isblue := got.pixels[o] > 200 && got.pixels[o + 2] < 50
			if x < zx - 2 {
				testing.expectf(t, !isblue, "cluster ink escaped to the default color at (%d,%d)", x, y)
				red_seen ||= isred
			} else if x > zx + 2 {
				blue_seen ||= isblue
			}
		}
	}
	testing.expect(t, red_seen && blue_seen, "both colors present")
}

@(test)
styled_rtl_colors_follow_visual_order :: proc(t: ^testing.T) {
	text := "abc שלום def"
	line: Line
	if !styled_line(t, &line, text, 32) {return}
	defer line_destroy(&line)
	scale := [2]f64{2, 2}
	ref_r, ref_b, got: Bitmap
	defer bitmap_destroy(&ref_r)
	defer bitmap_destroy(&ref_b)
	defer bitmap_destroy(&got)
	testing.expect_value(t, rasterize(&ref_r, &line, S_RED, scale), Error.None)
	testing.expect_value(t, rasterize(&ref_b, &line, S_BLUE, scale), Error.None)
	hs := strings.index(text, "ש")
	he := strings.index(text, " def")
	runs := [?]Color_Run{{hs, he, S_RED}}
	testing.expect_value(t, rasterize_styled(&got, &line, S_BLUE, runs[:], scale), Error.None)

	// Visual extent of the Hebrew stops (both affinities).
	lo, hi := math.INF_F64, -math.INF_F64
	for s in line.stops {
		if s.byte_offset >= hs && s.byte_offset <= he {
			lo = min(lo, s.primary, s.secondary)
			hi = max(hi, s.primary, s.secondary)
		}
	}
	x_lo := int(math.floor(lo * scale.x)) - got.left - 3
	x_hi := int(math.ceil(hi * scale.x)) - got.left + 3
	red_only, matched, total := 0, 0, 0
	for y in 0 ..< got.height {
		for x in 0 ..< got.width {
			o := y * got.stride + 4 * x
			if got.pixels[o + 3] == 0 {continue}
			total += 1
			eq_r, eq_b := true, true
			for c in 0 ..< 4 {
				eq_r &&= got.pixels[o + c] == ref_r.pixels[o + c]
				eq_b &&= got.pixels[o + c] == ref_b.pixels[o + c]
			}
			if eq_r || eq_b {matched += 1}
			if eq_r && !eq_b {
				red_only += 1
				testing.expectf(t, x >= x_lo && x < x_hi, "red outside the Hebrew visual extent at x=%d [%d,%d)", x, x_lo, x_hi)
			}
		}
	}
	testing.expect(t, red_only > 0, "Hebrew is red")
	testing.expectf(t, matched * 100 >= total * 95, "%d of %d ink pixels match a uniform reference", matched, total)
}

@(test)
styled_emoji_keep_native_colors_and_scale_alpha :: proc(t: ^testing.T) {
	line: Line
	if !styled_line(t, &line, "a😀", 40) {return}
	defer line_destroy(&line)
	testing.expect_value(t, len(line.stops), 3)
	scale := [2]f64{2, 2}
	got: Bitmap
	defer bitmap_destroy(&got)
	runs := [?]Color_Run{{1, 5, S_BLUE}}
	testing.expect_value(t, rasterize_styled(&got, &line, S_RED, runs[:], scale), Error.None)
	zx := styled_stop_px(&line, &got, scale.x, 1)
	seen := make(map[[3]u8]bool)
	defer delete(seen)
	for y in 0 ..< got.height {
		for x in zx ..< got.width {
			o := y * got.stride + 4 * x
			if got.pixels[o + 3] == 255 {
				seen[[3]u8{got.pixels[o], got.pixels[o + 1], got.pixels[o + 2]}] = true
			}
		}
	}
	testing.expectf(t, len(seen) > 3, "emoji keeps intrinsic colors (%d distinct)", len(seen))

	// Varying opacity applies to the emoji as well.
	bitmap_destroy(&got)
	half := [?]Color_Run{{1, 5, {0, 0, 1, 0.5}}}
	testing.expect_value(t, rasterize_styled(&got, &line, S_RED, half[:], scale), Error.None)
	max_a := 0
	for y in 0 ..< got.height {
		for x in zx + 2 ..< got.width {
			max_a = max(max_a, styled_alpha(&got, x, y))
		}
	}
	testing.expectf(t, max_a > 0 && max_a <= 129, "emoji alpha scaled by 0.5 (max %d)", max_a)
	testing.expect(t, styled_premultiplied(&got), "premultiplied")
}

// ---------------------------------------------------------------------------------
// Mapping against a linear oracle

@(private = "file")
Synthetic :: struct {
	table: Index_Table,
	stops: []Stop,
	text:  string,
}

// Stops at every scalar start the glue rules allow, with synthetic x positions.
@(private = "file")
synthetic_init :: proc(s: ^Synthetic, text: string) -> bool {
	s.text = text
	if index_table_init(&s.table, text) != .None {return false}
	count := len(s.table.bytes) - 1
	allowed, err := glue_allowed(text, count, context.allocator)
	if err != .None {return false}
	defer delete(allowed)
	list := make([dynamic]Stop)
	for k in 0 ..= count {
		if allowed[k] {
			append(&list, Stop{byte_offset = s.table.bytes[k], utf16_offset = s.table.units[k], primary = f64(k), secondary = f64(k)})
		}
	}
	s.stops = list[:]
	return true
}

@(private = "file")
synthetic_destroy :: proc(s: ^Synthetic) {
	index_table_destroy(&s.table)
	delete(s.stops)
}

// Linear oracle: project endpoints up with a scan, then take the first projected run
// containing the stop of the scalar's first byte.
@(private = "file")
oracle_color :: proc(s: ^Synthetic, runs: []Color_Run, dflt: [4]f32, scalar: int) -> [4]f32 {
	b := s.table.bytes[scalar]
	stop := 0
	for st in s.stops {
		if st.byte_offset <= b {stop = st.byte_offset}
	}
	ceil_scan :: proc(stops: []Stop, x: int) -> int {
		for st in stops {
			if st.byte_offset >= x {return st.byte_offset}
		}
		return x
	}
	for r in runs {
		pf, pt := ceil_scan(s.stops, r.from), ceil_scan(s.stops, r.to)
		if pf < pt && pf <= stop && stop < pt {
			return r.rgba
		}
	}
	return dflt
}

@(test)
styled_mapping_matches_linear_oracle :: proc(t: ^testing.T) {
	alphabet := [?]string{"a", "é", "日", "😀", "́"}
	palette := [?][4]f32{S_RED, S_GREEN, S_BLUE, S_CLEAR}
	dflt := S_YELLOW
	seed := u64(0x9E3779B97F4A7C15)
	next :: proc(state: ^u64) -> int {
		state^ = state^ * 6364136223846793005 + 1442695040888963407
		return int(state^ >> 33)
	}

	checked := 0
	idx: [4]int
	for len_ in 1 ..= 4 {
		total := 1
		for _ in 0 ..< len_ {total *= len(alphabet)}
		for code in 0 ..< total {
			parts: [4]string
			c := code
			for i in 0 ..< len_ {
				idx[i] = c % len(alphabet)
				c /= len(alphabet)
				parts[i] = alphabet[idx[i]]
			}
			text, _ := strings.concatenate(parts[:len_])
			defer delete(text)
			syn: Synthetic
			if !testing.expect(t, synthetic_init(&syn, text)) {return}
			defer synthetic_destroy(&syn)
			nb := len(syn.table.bytes)

			for trial in 0 ..< 6 {
				runs := make([dynamic]Color_Run)
				defer delete(runs)
				i := next(&seed) % 2
				for i < nb - 1 {
					j := i + 1 + next(&seed) % (nb - 1 - i)
					append(&runs, Color_Run{syn.table.bytes[i], syn.table.bytes[j], palette[next(&seed) % len(palette)]})
					i = j + next(&seed) % 2
				}
				m := Style_Map{&syn.table, syn.stops, runs[:], dflt}
				for k in 0 ..< nb - 1 {
					got, err := style_at_unit(&m, syn.table.units[k], nil)
					want := oracle_color(&syn, runs[:], dflt, k)
					if !testing.expectf(t, err == .None && got == want, "%q trial %d scalar %d: got %v want %v (%v)", text, trial, k, got, want, err) {
						return
					}
					checked += 1
				}
			}
		}
	}
	testing.expectf(t, checked > 5000, "enough mapping cases (%d)", checked)
}

@(test)
styled_mapping_rejects_impossible_native_indices :: proc(t: ^testing.T) {
	syn: Synthetic
	if !testing.expect(t, synthetic_init(&syn, "a😀é")) {return}
	defer synthetic_destroy(&syn)
	runs := [?]Color_Run{{1, 5, S_RED}}
	m := Style_Map{&syn.table, syn.stops, runs[:], S_BLUE}
	total := syn.table.units[len(syn.table.units) - 1]
	bad := [?]int{-1, min(int), max(int), total, total + 1, 2} // 2 is the low surrogate
	for u in bad {
		_, err := style_at_unit(&m, u, nil)
		testing.expectf(t, err == .Inconsistent_Ranges, "unit %d: %v", u, err)
	}
	// The combining mark (unit 4) is a legal scalar start; only its stop is glued.
	_, merr := style_at_unit(&m, 4, nil)
	testing.expect_value(t, merr, Error.None)
	// Repeated and descending indices are legal and independent of order.
	seq := [?]int{3, 1, 1, 0, 3, 3, 0}
	for u in seq {
		c, err := style_at_unit(&m, u, nil)
		want := S_RED if u == 1 else S_BLUE
		testing.expectf(t, err == .None && c == want, "unit %d got %v err %v", u, c, err)
	}
	// Mark-only range on a decomposed accent vanishes; [0,1) covers base and mark.
	mark_syn: Synthetic
	if !testing.expect(t, synthetic_init(&mark_syn, "é")) {return}
	defer synthetic_destroy(&mark_syn)
	mark := [?]Color_Run{{1, 3, S_RED}}
	mm := Style_Map{&mark_syn.table, mark_syn.stops, mark[:], S_BLUE}
	for u in 0 ..< 2 {
		c, _ := style_at_unit(&mm, u, nil)
		testing.expect_value(t, c, S_BLUE)
	}
	base := [?]Color_Run{{0, 1, S_RED}}
	mb := Style_Map{&mark_syn.table, mark_syn.stops, base[:], S_BLUE}
	for u in 0 ..< 2 {
		c, _ := style_at_unit(&mb, u, nil)
		testing.expect_value(t, c, S_RED)
	}
}

// ---------------------------------------------------------------------------------
// Adversarial input

@(test)
styled_rejects_bad_input_without_side_effects :: proc(t: ^testing.T) {
	line: Line
	if !styled_line(t, &line, "aé😀b") {return}
	defer line_destroy(&line)
	// bytes: a 0, é 1..2, 😀 3..6, b 7, end 8
	good := Color_Run{0, 1, S_RED}
	nan := f32(math.nan_f64())
	inf := f32(math.inf_f64(1))
	cases := [?]struct {
		name: string,
		runs: []Color_Run,
	} {
		{"reversed", {{3, 1, S_RED}}},
		{"empty interval", {{1, 1, S_RED}}},
		{"negative", {{-1, 1, S_RED}}},
		{"min and max", {{min(int), max(int), S_RED}}},
		{"past end", {{0, 9, S_RED}}},
		{"overlap", {{0, 3, S_RED}, {1, 3, S_BLUE}}},
		{"unordered", {{3, 7, S_RED}, {0, 1, S_BLUE}}},
		{"duplicate", {{0, 1, S_RED}, {0, 1, S_RED}}},
		{"continuation start", {{2, 3, S_RED}}},
		{"continuation end", {{0, 5, S_RED}}},
		{"bad last record", {{0, 1, S_RED}, {1, 3, S_BLUE}, {3, 7, S_GREEN}, {7, 99, S_RED}}},
		{"nan channel", {{0, 1, {nan, 0, 0, 1}}}},
		{"infinite channel", {{0, 1, {0, inf, 0, 1}}}},
		{"channel above one", {{0, 1, {0, 0, 1.5, 1}}}},
		{"negative channel", {{0, 1, {0, 0, 0, -0.1}}}},
		{"too many runs", {{0, 1, S_RED}, {1, 3, S_RED}, {3, 7, S_RED}, {7, 8, S_RED}, {8, 9, S_RED}}},
	}
	scale := [2]f64{2, 2}
	for c in cases {
		runs := make([]Color_Run, len(c.runs))
		copy(runs, c.runs)
		defer delete(runs)
		bm := Bitmap {
			width = 7,
		}
		err := rasterize_styled(&bm, &line, S_BLACK, runs, scale)
		testing.expectf(t, err == .Bad_Input, "%s: %v", c.name, err)
		testing.expectf(t, styled_zero(&bm), "%s: output not zero", c.name)
		same := len(runs) == len(c.runs)
		for r, i in runs {
			if r.from != c.runs[i].from || r.to != c.runs[i].to ||
				transmute([4]u32)r.rgba != transmute([4]u32)c.runs[i].rgba {
				same = false
			}
		}
		testing.expectf(t, same, "%s: runs were modified", c.name)
	}

	one := [?]Color_Run{good}
	bad_colors := [?][4]f32{{nan, 0, 0, 1}, {0, 0, 0, inf}, {2, 0, 0, 1}, {0, -1, 0, 1}}
	for col in bad_colors {
		bm: Bitmap
		testing.expect_value(t, rasterize_styled(&bm, &line, col, one[:], scale), Error.Bad_Input)
		testing.expect(t, styled_zero(&bm), "zero output")
	}
	bad_scales := [?][2]f64{{0, 1}, {1, 0}, {-1, 1}, {1, -2}, {math.nan_f64(), 1}, {1, math.inf_f64(1)}, {65, 1}, {1, 64.5}}
	for sc in bad_scales {
		bm: Bitmap
		testing.expectf(t, rasterize_styled(&bm, &line, S_BLACK, one[:], sc) == .Bad_Input, "scale %v", sc)
		testing.expect(t, styled_zero(&bm), "zero output")
	}

	// Owners.
	bm: Bitmap
	testing.expect_value(t, rasterize_styled(nil, &line, S_BLACK, one[:], scale), Error.Bad_Input)
	testing.expect_value(t, rasterize_styled(&bm, nil, S_BLACK, one[:], scale), Error.Bad_Input)
	zero_line: Line
	testing.expect_value(t, rasterize_styled(&bm, &zero_line, S_BLACK, one[:], scale), Error.Not_Ready)
	dead: Line
	if styled_line(t, &dead, "dead") {
		line_destroy(&dead)
		testing.expect_value(t, rasterize_styled(&bm, &dead, S_BLACK, one[:], scale), Error.Not_Ready)
	}
	empty: Line
	if styled_line(t, &empty, "") {
		defer line_destroy(&empty)
		testing.expect_value(t, rasterize_styled(&bm, &empty, S_BLACK, one[:], scale), Error.Bad_Input)
		testing.expect(t, styled_zero(&bm), "zero output")
	}
	testing.expect(t, line.text == "aé😀b", "line text unchanged")
}

@(test)
styled_oversized_geometry_is_too_large :: proc(t: ^testing.T) {
	long, _ := strings.repeat("W", 2000)
	defer delete(long)
	line: Line
	if !styled_line(t, &line, long, 200) {return}
	defer line_destroy(&line)
	runs := [?]Color_Run{{0, 1, S_RED}}
	bm: Bitmap
	err := rasterize_styled(&bm, &line, S_BLACK, runs[:], {1, 1})
	testing.expect_value(t, err, Error.Too_Large)
	testing.expect(t, styled_zero(&bm), "zero output record on error")
	bitmap_destroy(&bm)
}

// ---------------------------------------------------------------------------------
// Ownership and cost

@(private = "file")
Track :: struct {
	backing: runtime.Allocator,
	calls:   int,
	fail_at: int, // 1-based call index that fails; 0 never
	live:    int,
}

@(private = "file")
track_proc :: proc(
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
	tr := (^Track)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		tr.calls += 1
		if tr.fail_at > 0 && tr.calls == tr.fail_at {
			return nil, .Out_Of_Memory
		}
		res, err := tr.backing.procedure(tr.backing.data, mode, size, alignment, old_memory, old_size, loc)
		if err == nil {
			tr.live += size - old_size
		}
		return res, err
	case .Free:
		tr.live -= old_size
	}
	return tr.backing.procedure(tr.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
styled_every_allocation_failure_unwinds :: proc(t: ^testing.T) {
	line: Line
	if !styled_line(t, &line, "Hello fi → 日本語 😀 שלום", 20) {return}
	defer line_destroy(&line)
	palette := [?][4]f32{S_RED, S_BLUE, S_GREEN}
	runs := styled_runs_from_stops(&line, palette[:], 4)
	defer delete(runs)
	scale := [2]f64{2, 2}
	ref: Bitmap
	defer bitmap_destroy(&ref)
	testing.expect_value(t, rasterize_styled(&ref, &line, S_BLACK, runs, scale), Error.None)

	for force in 0 ..< 2 {
		probe := Styled_Probe {
			force_index_copy = force == 1,
		}
		tr := Track {
			backing = context.allocator,
		}
		alloc := runtime.Allocator{track_proc, &tr}
		count_bm: Bitmap
		testing.expect_value(t, rasterize_styled_impl(&count_bm, &line, S_BLACK, runs, scale, alloc, &probe), Error.None)
		testing.expect(t, styled_bitmaps_equal(&ref, &count_bm), "tracked allocator result equals the reference")
		bitmap_destroy(&count_bm)
		testing.expect_value(t, tr.live, 0)
		n := tr.calls
		testing.expect(t, n >= 1 + force, "allocations happened")
		for fail in 1 ..= n {
			tr.calls, tr.fail_at = 0, fail
			p := Styled_Probe {
				force_index_copy = force == 1,
			}
			bm: Bitmap
			err := rasterize_styled_impl(&bm, &line, S_BLACK, runs, scale, alloc, &p)
			testing.expectf(t, err == .Allocation, "force %d fail %d: %v", force, fail, err)
			testing.expectf(t, styled_zero(&bm), "force %d fail %d: output record not zero", force, fail)
			bitmap_destroy(&bm)
			testing.expectf(t, tr.live == 0, "force %d fail %d: %d bytes leaked", force, fail, tr.live)
		}
		// Reuse after failures.
		tr.calls, tr.fail_at = 0, 0
		for _ in 0 ..< 5 {
			bm: Bitmap
			testing.expect_value(t, rasterize_styled_impl(&bm, &line, S_BLACK, runs, scale, alloc, nil), Error.None)
			bitmap_destroy(&bm)
		}
		testing.expect_value(t, tr.live, 0)
	}
}

@(test)
styled_fragmented_line_has_bounded_work :: proc(t: ^testing.T) {
	text, _ := strings.repeat("ab", 750)
	defer delete(text)
	line: Line
	if !styled_line(t, &line, text, 9) {return}
	defer line_destroy(&line)
	palette := [?][4]f32{S_RED, S_BLUE}
	runs := styled_runs_from_stops(&line, palette[:], 0)
	defer delete(runs)
	testing.expect_value(t, len(runs), 1500)
	scale := [2]f64{1, 1}

	results: [2]Bitmap
	defer bitmap_destroy(&results[0])
	defer bitmap_destroy(&results[1])
	for force in 0 ..< 2 {
		probe := Styled_Probe {
			force_index_copy = force == 1,
		}
		err := rasterize_styled_impl(&results[force], &line, S_BLACK, runs, scale, context.allocator, &probe)
		if !testing.expectf(t, err == .None, "fragmented line: %v", err) {return}
		testing.expect_value(t, probe.bitmaps, 1)
		testing.expect(t, probe.glyphs > 0 && probe.glyphs <= len(text), "each glyph inspected once")
		testing.expect(t, probe.draw_calls == probe.spans && probe.spans <= probe.glyphs, "one draw per span, never more than glyphs")
		per_glyph := search_steps(len(line.table.units)) + search_steps(len(line.stops)) + search_steps(len(runs))
		testing.expectf(t, probe.lookup_steps <= probe.glyphs * per_glyph, "lookups %d exceed %d", probe.lookup_steps, probe.glyphs * per_glyph)
		// Core Text may or may not hand out its index pointer; either way the scratch is
		// at most one buffer for the largest native run, never one per fragment.
		testing.expect(t, probe.scratch_bytes <= probe.glyphs * size_of(int), "one bounded index buffer")
		if force == 1 {
			testing.expect(t, probe.scratch_bytes > 0, "forced copy path used its buffer")
		}
		testing.expect(t, styled_premultiplied(&results[force]), "premultiplied")
	}
	testing.expect(t, styled_bitmaps_equal(&results[0], &results[1]), "pointer and copy paths agree")
}

// ---------------------------------------------------------------------------------
// Real offscreen Metal compositing

@(private = "file")
Styled_Fx :: struct {
	bm:     Bitmap,
	sprite: Sprite,
}

@(private = "file")
styled_render :: proc(
	t: ^testing.T,
	g: ^Gpu,
	lw, lh: f64,
	w, h: int,
	clear: MTL.ClearColor,
	draws: []Draw,
) -> (
	img: Image,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	tex := g.renderer.device->newTextureWithDescriptor(td)
	if !testing.expect(t, tex != nil, "target allocation") {
		return
	}
	defer tex->release()

	stride := align_up_test(4 * w, 256)
	buffer := g.renderer.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
	if !testing.expect(t, buffer != nil, "readback buffer allocation") {
		return
	}
	defer buffer->release()

	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tex)
	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {
		return
	}
	enc_ok, enc_err := metal.encode_quads(&g.renderer, cmd, rpd, lw, lh, nil, clear)
	if !testing.expectf(t, enc_ok, "encode_quads: %s", enc_err) {
		return
	}
	if err := encode(&g.painter, cmd, tex, {lw, lh}, draws); !testing.expectf(t, err == .None, "encode: %v", err) {
		return
	}
	return blit_and_read(t, cmd, tex, buffer, w, h, stride)
}

// True when the premultiplied pixel is predominantly the given pure color.
@(private = "file")
styled_is_color :: proc(img: Image, x, y: int, want: [3]int) -> bool {
	p := px(img, x, y)
	if p[3] < 64 {return false}
	for c in 0 ..< 3 {
		if want[c] == 1 {
			if p[c] * 10 < p[3] * 9 {return false}
		} else if p[c] * 10 > p[3] {
			return false
		}
	}
	return true
}

@(test)
styled_metal_composites_one_sprite_at_each_scale :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	LW_, LH_ := 240.0, 64.0
	scales := [?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}
	palette_a := [?][4]f32{S_RED, S_BLUE, S_GREEN}
	palette_b := [?][4]f32{{1, 0, 0, 0.6}, {0, 0, 1, 0.5}, {0, 0.6, 0, 0.7}}
	for sc in scales {
		W := int(math.round(LW_ * sc.x))
		H := int(math.round(LH_ * sc.y))
		scale, sok := scale_for_target(LW_, LH_, W, H)
		if !testing.expect(t, sok, "scale from actual extents") {continue}

		fx: [2]Styled_Fx
		defer for &f in fx {sprite_destroy(&f.sprite)}
		defer for &f in fx {bitmap_destroy(&f.bm)}
		line: Line
		if !styled_line(t, &line, "日本語 Ab😀 שלום", 20) {continue}
		runs_a := styled_runs_from_stops(&line, palette_a[:], 0)
		runs_b := styled_runs_from_stops(&line, palette_b[:], 5)
		e1 := rasterize_styled(&fx[0].bm, &line, S_BLACK, runs_a, scale)
		e2 := rasterize_styled(&fx[1].bm, &line, {0, 0, 0, 0.4}, runs_b, scale)
		delete(runs_a)
		delete(runs_b)
		line_destroy(&line) // the bitmaps are independent of the line
		if !testing.expectf(t, e1 == .None && e2 == .None, "rasterize_styled: %v %v", e1, e2) {continue}
		testing.expect(t, styled_premultiplied(&fx[0].bm) && styled_premultiplied(&fx[1].bm), "premultiplied")
		if !testing.expect_value(t, upload(&fx[0].sprite, &g.painter, &fx[0].bm), Error.None) {continue}
		if !testing.expect_value(t, upload(&fx[1].sprite, &g.painter, &fx[1].bm), Error.None) {continue}

		pen_a := [2]f64{10.3, 40.7}
		pen_b := [2]f64{14.6, 38.2}
		clip := metal.Rect{60, 0, 100, 64}
		single := [?]Draw{{sprite = &fx[0].sprite, baseline = pen_a, clip = FULL_CLIP}}
		both := [?]Draw{
			{sprite = &fx[0].sprite, baseline = pen_a, clip = FULL_CLIP},
			{sprite = &fx[1].sprite, baseline = pen_b, clip = FULL_CLIP},
		}
		clipped := [?]Draw{
			{sprite = &fx[0].sprite, baseline = pen_a, clip = clip},
			{sprite = &fx[1].sprite, baseline = pen_b, clip = clip},
		}
		bms := [?]^Bitmap{&fx[0].bm, &fx[1].bm}
		clear_none := MTL.ClearColor{0, 0, 0, 0}
		clear_opaque := MTL.ClearColor{0.2, 0.4, 0.6, 1}

		model_single := cpu_model(clear_none, LW_, LH_, W, H, single[:], bms[:1])
		model_both := cpu_model(clear_opaque, LW_, LH_, W, H, both[:], bms[:])
		model_clip := cpu_model(clear_none, LW_, LH_, W, H, clipped[:], bms[:])
		defer delete(model_single)
		defer delete(model_both)
		defer delete(model_clip)
		// The bitmaps are no longer needed once the sprites hold the pixels.
		bitmap_destroy(&fx[0].bm)
		bitmap_destroy(&fx[1].bm)

		if img, ok := styled_render(t, &g, LW_, LH_, W, H, clear_none, single[:]); ok {
			defer image_destroy(&img)
			expect_matches_model(t, "single sprite", img, model_single, 2)
			reds, blues, greens := 0, 0, 0
			for y in 0 ..< H {
				for x in 0 ..< W {
					if styled_is_color(img, x, y, {1, 0, 0}) {reds += 1}
					if styled_is_color(img, x, y, {0, 0, 1}) {blues += 1}
					if styled_is_color(img, x, y, {0, 1, 0}) {greens += 1}
				}
			}
			testing.expectf(t, reds > 0 && blues > 0 && greens > 0, "scale %v: known colors present (r%d b%d g%d)", sc, reds, blues, greens)
		}
		if img, ok := styled_render(t, &g, LW_, LH_, W, H, clear_opaque, both[:]); ok {
			defer image_destroy(&img)
			expect_matches_model(t, "translucent overlap on opaque background", img, model_both, 2)
		}
		if img, ok := styled_render(t, &g, LW_, LH_, W, H, clear_none, clipped[:]); ok {
			defer image_destroy(&img)
			expect_matches_model(t, "clip through ink", img, model_clip, 2)
		}
	}
}

// ---------------------------------------------------------------------------------
// Independent differential, boundary and delegated-path allocation tests

// Differential: random per-glyph color assignment on widely separated glyphs must equal,
// zone by zone, the uniform raster of the chosen color (or be fully clear for a
// transparent override). The reference is built only from `rasterize`.
@(test)
styled_differential_random_assignments_match_zone_references :: proc(t: ^testing.T) {
	text := "T   L   7   E   F"
	line: Line
	if !styled_line(t, &line, text, 28) {return}
	defer line_destroy(&line)
	if !testing.expect_value(t, len(line.stops), len(text) + 1) {return}

	colors := [?][4]f32{S_RED, S_GREEN, S_BLUE, S_CLEAR, S_BLACK}
	scales := [?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}
	for scale in scales {
		refs: [len(colors)]Bitmap
		defer for &r in refs {bitmap_destroy(&r)}
		for c, i in colors {
			if !testing.expect_value(t, rasterize(&refs[i], &line, c, scale), Error.None) {return}
		}
		state := u64(0xD1B54A32D192ED03)
		for trial in 0 ..< 40 {
			choice: [5]int // index into colors; the default (black) shares reference 4
			runs := make([dynamic]Color_Run)
			defer delete(runs)
			for k in 0 ..< 5 {
				state = state * 6364136223846793005 + 1442695040888963407
				pick := int(state >> 33) % (len(colors) + 1)
				if pick == len(colors) {
					choice[k] = 4
					continue
				}
				choice[k] = pick
				append(&runs, Color_Run{4 * k, 4 * k + 1, colors[pick]})
			}
			if len(runs) == 0 {continue}
			got: Bitmap
			defer bitmap_destroy(&got)
			err := rasterize_styled(&got, &line, S_BLACK, runs[:], scale)
			if !testing.expectf(t, err == .None, "trial %d: %v", trial, err) {return}
			// The default stays opaque, so the bitmap keeps the full line geometry even when
			// every glyph is overridden with a transparent color.
			if !testing.expect(t, styled_same_geometry(&refs[4], &got), "geometry") {return}
			for k in 0 ..< 5 {
				x0 := 0 if k == 0 else styled_stop_px(&line, &got, scale.x, 4 * k - 1)
				x1 := got.width if k == 4 else styled_stop_px(&line, &got, scale.x, 4 * k + 2)
				ref := &refs[choice[k]]
				if bitmap_empty(ref) {
					// Transparent reference: the zone must hold no ink at all.
					for y in 0 ..< got.height {
						for x in x0 ..< x1 {
							if styled_alpha(&got, x, y) != 0 {
								testing.expectf(t, false, "trial %d scale %v glyph %d: ink in a cleared zone at (%d,%d)", trial, scale, k, x, y)
								return
							}
						}
					}
					continue
				}
				for y in 0 ..< got.height {
					for x in x0 ..< x1 {
						o := y * got.stride + 4 * x
						for ch in 0 ..< 4 {
							if got.pixels[o + ch] != ref.pixels[o + ch] {
								testing.expectf(t, false, "trial %d scale %v glyph %d differs at (%d,%d)", trial, scale, k, x, y)
								return
							}
						}
					}
				}
			}
		}
	}
}

// Boundary: exact limits of the accepted range grammar.
@(test)
styled_range_boundaries :: proc(t: ^testing.T) {
	line: Line
	if !styled_line(t, &line, "ab") {return}
	defer line_destroy(&line)
	scale := [2]f64{1, 1}

	accepted := [?][]Color_Run {
		{{0, 1, S_RED}, {1, 2, S_BLUE}}, // as many runs as scalars, adjacent
		{{1, 2, S_BLUE}}, // ends exactly at the byte length
		{{0, 2, S_BLUE}}, // whole line
		{{0, 1, S_RED}}, // starts at zero
	}
	for runs, i in accepted {
		bm: Bitmap
		defer bitmap_destroy(&bm)
		err := rasterize_styled(&bm, &line, S_BLACK, runs, scale)
		testing.expectf(t, err == .None, "accepted case %d: %v", i, err)
		testing.expectf(t, !bitmap_empty(&bm) && styled_premultiplied(&bm), "accepted case %d: visible premultiplied bitmap", i)
	}
	rejected := [?][]Color_Run {
		{{2, 2, S_RED}}, // empty at the end
		{{2, 3, S_RED}}, // starts at the end
		{{0, 3, S_RED}}, // one past the end
		{{0, 1, S_RED}, {0, 2, S_BLUE}}, // starts before the previous end
		{{1, 2, S_RED}, {0, 1, S_BLUE}}, // unordered but touching
		{{0, 1, S_RED}, {1, 2, S_BLUE}, {2, 2, S_RED}}, // more runs than scalars
	}
	for runs, i in rejected {
		bm := Bitmap {
			height = 3,
		}
		err := rasterize_styled(&bm, &line, S_BLACK, runs, scale)
		testing.expectf(t, err == .Bad_Input, "rejected case %d: %v", i, err)
		testing.expectf(t, styled_zero(&bm), "rejected case %d: output not zero", i)
	}

	// A whole-line override equals the uniform raster of that color.
	ref, got: Bitmap
	defer bitmap_destroy(&ref)
	defer bitmap_destroy(&got)
	testing.expect_value(t, rasterize(&ref, &line, S_BLUE, scale), Error.None)
	whole := [?]Color_Run{{0, 2, S_BLUE}}
	testing.expect_value(t, rasterize_styled(&got, &line, S_RED, whole[:], scale), Error.None)
	testing.expect(t, styled_bitmaps_equal(&ref, &got), "whole-line override equals uniform raster")
}

// Allocation: the delegated (collapsed, uniform and invisible) paths unwind on every
// allocator failure and leave nothing live.
@(test)
styled_delegated_paths_unwind_on_allocation_failure :: proc(t: ^testing.T) {
	// Decomposed accent: bytes 0, 1 (mark), 3 (x), 4. [1,3) collapses onto the default.
	line: Line
	if !styled_line(t, &line, "e\u0301x", 24) {return}
	defer line_destroy(&line)
	collapsed := [?]Color_Run{{1, 3, S_RED}}
	uniform := [?]Color_Run{{0, 4, S_BLUE}}
	invisible := [?]Color_Run{{0, 4, S_CLEAR}}
	cases := [?]struct {
		name: string,
		runs: []Color_Run,
	}{{"collapsed mark", collapsed[:]}, {"whole-line uniform", uniform[:]}, {"transparent", invisible[:]}}
	for c in cases {
		tr := Track {
			backing = context.allocator,
		}
		alloc := runtime.Allocator{track_proc, &tr}
		ok_bm: Bitmap
		err := rasterize_styled_impl(&ok_bm, &line, S_BLACK, c.runs, {2, 2}, alloc, nil)
		testing.expectf(t, err == .None, "%s: %v", c.name, err)
		bitmap_destroy(&ok_bm)
		testing.expectf(t, tr.live == 0, "%s: %d bytes live after destroy", c.name, tr.live)
		n := tr.calls
		for fail in 1 ..= n {
			tr.calls, tr.fail_at = 0, fail
			bm: Bitmap
			ferr := rasterize_styled_impl(&bm, &line, S_BLACK, c.runs, {2, 2}, alloc, nil)
			testing.expectf(t, ferr == .Allocation, "%s fail %d: %v", c.name, fail, ferr)
			testing.expectf(t, bm.pixels == nil, "%s fail %d: pixels kept", c.name, fail)
			bitmap_destroy(&bm)
			testing.expectf(t, tr.live == 0, "%s fail %d: %d bytes leaked", c.name, fail, tr.live)
		}
	}
}

// ---------------------------------------------------------------------------------
// Round 2: native ligature, intra-run RTL split, fused composite, validation order

@(private = "file")
styled_native_glyphs :: proc(line: ^Line) -> int {
	array := CT.LineGetGlyphRuns(line.ct_line)
	if array == nil {return 0}
	n := 0
	for i in 0 ..< int(CF.ArrayGetCount(array)) {
		run := CT.RunRef(CF.ArrayGetValueAtIndex(array, CF.Index(i)))
		if run != nil {n += int(CT.RunGetGlyphCount(run))}
	}
	return n
}

// Counts opaque-ish pixels that are predominantly the pure color `want` (r, g, b flags)
// and reports their horizontal extent. Bitmap bytes are B, G, R, A premultiplied.
@(private = "file")
styled_extent :: proc(bm: ^Bitmap, want: [3]int) -> (min_x, max_x, count: int) {
	min_x, max_x = max(int), -1
	for y in 0 ..< bm.height {
		for x in 0 ..< bm.width {
			o := y * bm.stride + 4 * x
			a := int(bm.pixels[o + 3])
			if a < 200 {continue}
			ch := [3]int{int(bm.pixels[o + 2]), int(bm.pixels[o + 1]), int(bm.pixels[o])}
			ok := true
			for c in 0 ..< 3 {
				if want[c] == 1 {
					if ch[c] * 10 < a * 9 {ok = false}
				} else if ch[c] * 10 > a {
					ok = false
				}
			}
			if ok {
				count += 1
				min_x = min(min_x, x)
				max_x = max(max_x, x)
			}
		}
	}
	return
}

// Observed native ligature: a system font that really shapes "fi" or "fl" into one glyph
// is located at run time (the test fails if none ligates). A color boundary placed inside
// the ligature must neither split its ink nor change geometry: the single glyph takes the
// color of the cluster it starts in, byte for byte equal to the uniform raster.
@(test)
styled_split_inside_confirmed_ligature :: proc(t: ^testing.T) {
	families := [?]string{"Hoefler Text", "Palatino", "Baskerville", "Didot", "Times New Roman", "Georgia", "Zapfino", "Apple Chancery", ""}
	candidates := [?]string{"fi", "fl"}
	line: Line
	text := ""
	found_family := ""
	found := false
	for family in families {
		for cand in candidates {
			l: Line
			if line_init(&l, cand, family, 64) != .None {continue}
			if styled_native_glyphs(&l) < len(cand) { // ASCII: bytes == scalars
				line = l
				text = cand
				found_family = family
				found = true
				break
			}
			line_destroy(&l)
		}
		if found {break}
	}
	if !testing.expect(t, found, "no candidate system font shaped fi/fl into one glyph") {return}
	defer line_destroy(&line)
	testing.expectf(t, styled_native_glyphs(&line) < len(text), "ligature confirmed (family %q)", found_family)

	before := snapshot_take(&line)
	defer delete(before.stops)
	scales := [?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}
	for scale in scales {
		ref_r, ref_b, got: Bitmap
		defer bitmap_destroy(&ref_r)
		defer bitmap_destroy(&ref_b)
		defer bitmap_destroy(&got)
		testing.expect_value(t, rasterize(&ref_r, &line, S_RED, scale), Error.None)
		testing.expect_value(t, rasterize(&ref_b, &line, S_BLUE, scale), Error.None)

		// Boundary inside the ligature: the glyph belongs to the first scalar, so red.
		inner := [?]Color_Run{{1, len(text), S_BLUE}}
		testing.expect_value(t, rasterize_styled(&got, &line, S_RED, inner[:], scale), Error.None)
		testing.expectf(t, styled_bitmaps_equal(&ref_r, &got), "%q scale %v: ligature split by a color boundary or moved", found_family, scale)
		_, _, blue_px := styled_extent(&got, {0, 0, 1})
		testing.expect_value(t, blue_px, 0)

		// Mirror: the first scalar overridden, the rest default.
		bitmap_destroy(&got)
		lead := [?]Color_Run{{0, 1, S_BLUE}}
		testing.expect_value(t, rasterize_styled(&got, &line, S_RED, lead[:], scale), Error.None)
		testing.expectf(t, styled_bitmaps_equal(&ref_b, &got), "%q scale %v: lead override did not take the whole ligature", found_family, scale)
	}
	after := snapshot_take(&line)
	defer delete(after.stops)
	testing.expect(t, snapshot_same(&before, &after), "line unchanged by styling")
}

// A boundary inside one RTL run: the logically first Hebrew letter is red and the last is
// green. Visual order is right to left, so red ink lies strictly right of green ink, and
// swapping the colors flips the order.
@(test)
styled_rtl_split_inside_one_run_follows_visual_order :: proc(t: ^testing.T) {
	text := "abc שלום def"
	line: Line
	if !styled_line(t, &line, text, 40) {return}
	defer line_destroy(&line)
	first := strings.index(text, "ש")
	last := strings.index(text, "ם")
	if !testing.expect(t, first >= 0 && last > first + 2, "letters located") {return}
	scales := [?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}
	for scale in scales {
		a, b: Bitmap
		defer bitmap_destroy(&a)
		defer bitmap_destroy(&b)
		red_first := [?]Color_Run{{first, first + 2, S_RED}, {last, last + 2, S_GREEN}}
		green_first := [?]Color_Run{{first, first + 2, S_GREEN}, {last, last + 2, S_RED}}
		if !testing.expect_value(t, rasterize_styled(&a, &line, S_BLUE, red_first[:], scale), Error.None) {continue}
		if !testing.expect_value(t, rasterize_styled(&b, &line, S_BLUE, green_first[:], scale), Error.None) {continue}
		testing.expect(t, styled_premultiplied(&a) && styled_premultiplied(&b), "premultiplied")

		r_lo, _, r_n := styled_extent(&a, {1, 0, 0})
		_, g_hi, g_n := styled_extent(&a, {0, 1, 0})
		testing.expectf(t, r_n > 0 && g_n > 0, "scale %v: both colors present (r%d g%d)", scale, r_n, g_n)
		testing.expectf(t, r_lo > g_hi, "scale %v: logically first letter must be right of the last (red min x %d, green max x %d)", scale, r_lo, g_hi)

		g_lo, _, g2_n := styled_extent(&b, {0, 1, 0})
		_, r_hi, r2_n := styled_extent(&b, {1, 0, 0})
		testing.expectf(t, r2_n > 0 && g2_n > 0, "scale %v swapped: both colors present", scale)
		testing.expectf(t, g_lo > r_hi, "scale %v swapped: order flips with the colors (green min x %d, red max x %d)", scale, g_lo, r_hi)
		testing.expect(t, styled_same_geometry(&a, &b), "same geometry")
	}
}

// Validation precedes every delegation shortcut: invalid runs fail even when the default
// is transparent, or when the offending run collapses onto the default.
@(test)
styled_validation_precedes_every_shortcut :: proc(t: ^testing.T) {
	line: Line
	if !styled_line(t, &line, "éx", 24) {return}
	defer line_destroy(&line)
	nan := f32(math.nan_f64())
	cases := [?]struct {
		name: string,
		dflt: [4]f32,
		runs: []Color_Run,
	} {
		{"nan on collapsed mark, opaque default", S_BLACK, {{1, 3, {nan, 0, 0, 0}}}},
		{"nan on collapsed mark, clear default", S_CLEAR, {{1, 3, {nan, 0, 0, 0}}}},
		{"out of range, clear default", S_CLEAR, {{0, 9, S_CLEAR}}},
		{"continuation start, clear run", S_CLEAR, {{2, 3, S_CLEAR}}},
		{"continuation start, clear default and mark", S_CLEAR, {{2, 4, S_RED}}},
		{"overlap of transparent runs", S_CLEAR, {{0, 3, S_CLEAR}, {1, 4, S_CLEAR}}},
		{"reversed identical color", S_RED, {{3, 0, S_RED}}},
	}
	for c in cases {
		bm := Bitmap {
			width  = 3,
			height = 5,
		}
		err := rasterize_styled(&bm, &line, c.dflt, c.runs, {2, 2})
		testing.expectf(t, err == .Bad_Input, "%s: %v", c.name, err)
		testing.expectf(t, styled_zero(&bm), "%s: output not zero", c.name)
	}
}

// Fragmented line with combining marks and repeated adjacent colors.
@(test)
styled_fragmented_marks_line_has_bounded_work :: proc(t: ^testing.T) {
	text, _ := strings.repeat("aéb", 400)
	defer delete(text)
	line: Line
	if !styled_line(t, &line, text, 9) {return}
	defer line_destroy(&line)
	palette := [?][4]f32{S_RED, S_RED, S_BLUE} // adjacent repeats and a cycle
	runs := styled_runs_from_stops(&line, palette[:], 0)
	defer delete(runs)
	testing.expect_value(t, len(runs), 1200) // one per grapheme stop interval
	scale := [2]f64{1, 1}

	results: [2]Bitmap
	defer bitmap_destroy(&results[0])
	defer bitmap_destroy(&results[1])
	for force in 0 ..< 2 {
		probe := Styled_Probe {
			force_index_copy = force == 1,
		}
		err := rasterize_styled_impl(&results[force], &line, S_BLACK, runs, scale, context.allocator, &probe)
		if !testing.expectf(t, err == .None, "fragmented marks line: %v", err) {return}
		testing.expect_value(t, probe.bitmaps, 1)
		testing.expect(t, probe.glyphs > 0 && probe.glyphs <= len(text), "each glyph inspected once")
		testing.expect(t, probe.draw_calls == probe.spans && probe.spans <= probe.glyphs, "one draw per span, never more than glyphs")
		per_glyph := search_steps(len(line.table.units)) + search_steps(len(line.stops)) + search_steps(len(runs))
		testing.expectf(t, probe.lookup_steps <= probe.glyphs * per_glyph, "lookups %d exceed %d", probe.lookup_steps, probe.glyphs * per_glyph)
		testing.expect(t, probe.scratch_bytes <= probe.glyphs * size_of(int), "one bounded index buffer")
		testing.expect(t, styled_premultiplied(&results[force]), "premultiplied")
	}
	testing.expect(t, styled_bitmaps_equal(&results[0], &results[1]), "pointer and copy paths agree")
}

// Renders `quads` then `draws` either through the standalone two-pass path
// (metal.encode_quads + encode) or the fused `encode_composite`, with real readback.
@(private = "file")
styled_render_path :: proc(
	t: ^testing.T,
	g: ^Gpu,
	lw, lh: f64,
	w, h: int,
	clear: MTL.ClearColor,
	quads: []metal.Quad,
	draws: []Draw,
	fused: bool,
) -> (
	img: Image,
	ok: bool,
) {
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()

	td := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(metal.PIXEL_FORMAT, NS.UInteger(w), NS.UInteger(h), false)
	td->setUsage({.RenderTarget})
	td->setStorageMode(.Private)
	tex := g.renderer.device->newTextureWithDescriptor(td)
	if !testing.expect(t, tex != nil, "target allocation") {
		return
	}
	defer tex->release()
	stride := align_up_test(4 * w, 256)
	buffer := g.renderer.device->newBufferWithLength(NS.UInteger(stride * h), MTL.ResourceOptions{})
	if !testing.expect(t, buffer != nil, "readback buffer allocation") {
		return
	}
	defer buffer->release()

	rpd := MTL.RenderPassDescriptor.renderPassDescriptor()
	rpd->colorAttachments()->object(0)->setTexture(tex)
	cmd := g.renderer.queue->commandBuffer()
	if !testing.expect(t, cmd != nil, "command buffer") {
		return
	}
	if fused {
		if err := encode_composite(&g.painter, cmd, rpd, {lw, lh}, quads, draws, clear); !testing.expectf(t, err == .None, "encode_composite: %v", err) {
			return
		}
	} else {
		enc_ok, enc_err := metal.encode_quads(&g.renderer, cmd, rpd, lw, lh, quads, clear)
		if !testing.expectf(t, enc_ok, "encode_quads: %s", enc_err) {
			return
		}
		if err := encode(&g.painter, cmd, tex, {lw, lh}, draws); !testing.expectf(t, err == .None, "encode: %v", err) {
			return
		}
	}
	return blit_and_read(t, cmd, tex, buffer, w, h, stride)
}

@(private = "file")
styled_image_delta :: proc(a, b: Image) -> (differing, max_delta: int) {
	if a.w != b.w || a.h != b.h || len(a.pixels) != len(b.pixels) {
		return -1, -1
	}
	for i in 0 ..< len(a.pixels) {
		d := abs(int(a.pixels[i]) - int(b.pixels[i]))
		if d != 0 {
			differing += 1
			max_delta = max(max_delta, d)
		}
	}
	return
}

@(private = "file")
Fused_Case :: struct {
	name:  string,
	clear: MTL.ClearColor,
	quads: []metal.Quad,
	draws: []Draw,
	model: [][4]f64, // nil when quads are present (the CPU model has no quads)
}

// Styled sprites through the fused `encode_composite` (quads then sprites in one encoder)
// must equal the standalone two-pass reference exactly, and match the CPU model when no
// quads are present, at 1x, 2x and fractional scale, over transparent and opaque clears,
// with translucent overlap and clipping through ink. Untouched pixels are part of the
// whole-image comparison.
@(test)
styled_encode_composite_matches_two_pass_and_model :: proc(t: ^testing.T) {
	g: Gpu
	if !gpu_init(t, &g) {return}
	defer gpu_destroy(&g)

	LW_, LH_ := 240.0, 64.0
	scales := [?][2]f64{{1, 1}, {2, 2}, {1.25, 1.5}}
	palette_a := [?][4]f32{S_RED, S_BLUE, S_GREEN}
	palette_b := [?][4]f32{{1, 0, 0, 0.6}, {0, 0, 1, 0.5}, {0, 0.6, 0, 0.7}}
	for sc in scales {
		W := int(math.round(LW_ * sc.x))
		H := int(math.round(LH_ * sc.y))
		scale, sok := scale_for_target(LW_, LH_, W, H)
		if !testing.expect(t, sok, "scale from actual extents") {continue}

		fx: [2]Styled_Fx
		defer for &f in fx {sprite_destroy(&f.sprite)}
		defer for &f in fx {bitmap_destroy(&f.bm)}
		line: Line
		if !styled_line(t, &line, "日本語 Ab😀 שלום", 20) {continue}
		runs_a := styled_runs_from_stops(&line, palette_a[:], 0)
		runs_b := styled_runs_from_stops(&line, palette_b[:], 5)
		e1 := rasterize_styled(&fx[0].bm, &line, S_BLACK, runs_a, scale)
		e2 := rasterize_styled(&fx[1].bm, &line, {0, 0, 0, 0.4}, runs_b, scale)
		delete(runs_a)
		delete(runs_b)
		line_destroy(&line)
		if !testing.expectf(t, e1 == .None && e2 == .None, "rasterize_styled: %v %v", e1, e2) {continue}
		if !testing.expect_value(t, upload(&fx[0].sprite, &g.painter, &fx[0].bm), Error.None) {continue}
		if !testing.expect_value(t, upload(&fx[1].sprite, &g.painter, &fx[1].bm), Error.None) {continue}

		pen_a := [2]f64{10.3, 40.7}
		pen_b := [2]f64{14.6, 38.2}
		clip := metal.Rect{60, 0, 100, 64}
		full := metal.Rect{0, 0, LW_, LH_}
		both := [?]Draw {
			{sprite = &fx[0].sprite, baseline = pen_a, clip = FULL_CLIP},
			{sprite = &fx[1].sprite, baseline = pen_b, clip = FULL_CLIP},
		}
		clipped := [?]Draw {
			{sprite = &fx[0].sprite, baseline = pen_a, clip = clip},
			{sprite = &fx[1].sprite, baseline = pen_b, clip = clip},
		}
		quads := [?]metal.Quad {
			{bounds = {20, 10, 120, 30}, clip = full, rgba = {1, 1, 0, 1}},
			{bounds = {90, 20, 100, 36}, clip = full, rgba = {0.1, 0.9, 0.3, 0.5}},
		}
		bms := [?]^Bitmap{&fx[0].bm, &fx[1].bm}
		clear_none := MTL.ClearColor{0, 0, 0, 0}
		clear_opaque := MTL.ClearColor{0.2, 0.4, 0.6, 1}

		model_none := cpu_model(clear_none, LW_, LH_, W, H, both[:], bms[:])
		model_opaque := cpu_model(clear_opaque, LW_, LH_, W, H, both[:], bms[:])
		model_clip := cpu_model(clear_none, LW_, LH_, W, H, clipped[:], bms[:])
		defer delete(model_none)
		defer delete(model_opaque)
		defer delete(model_clip)
		bitmap_destroy(&fx[0].bm)
		bitmap_destroy(&fx[1].bm)

		cases := [?]Fused_Case {
			{"transparent clear, two sprites", clear_none, nil, both[:], model_none},
			{"opaque clear, translucent overlap", clear_opaque, nil, both[:], model_opaque},
			{"clip through ink", clear_none, nil, clipped[:], model_clip},
			{"quads under sprites, transparent clear", clear_none, quads[:], both[:], nil},
			{"quads under sprites, opaque clear", clear_opaque, quads[:], clipped[:], nil},
		}
		for c, ci in cases {
			two, tok := styled_render_path(t, &g, LW_, LH_, W, H, c.clear, c.quads, c.draws, false)
			if !tok {continue}
			defer image_destroy(&two)
			fus, fok := styled_render_path(t, &g, LW_, LH_, W, H, c.clear, c.quads, c.draws, true)
			if !fok {continue}
			defer image_destroy(&fus)
			diff, max_delta := styled_image_delta(two, fus)
			testing.expectf(t, diff == 0, "scale %v %s: fused differs from two-pass in %d bytes (max channel delta %d)", sc, c.name, diff, max_delta)
			if c.model != nil {
				expect_matches_model(t, c.name, fus, c.model, 2)
			}
			if ci == 0 {
				// The styled content is actually composited: known colors reach the target.
				reds, blues, greens := 0, 0, 0
				for y in 0 ..< H {
					for x in 0 ..< W {
						if styled_is_color(fus, x, y, {1, 0, 0}) {reds += 1}
						if styled_is_color(fus, x, y, {0, 0, 1}) {blues += 1}
						if styled_is_color(fus, x, y, {0, 1, 0}) {greens += 1}
					}
				}
				testing.expectf(t, reds > 0 && blues > 0 && greens > 0, "scale %v: known colors present (r%d b%d g%d)", sc, reds, blues, greens)
			}
		}
	}
}
