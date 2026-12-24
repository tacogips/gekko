#+test
package gekko_popup

// Expected values come from docs/migration/gekko-popup.md, from the rows Lean
// evaluates (POPUP_PLACE_ORACLE) or from restated consumer formulas.

import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
AREA :: Rect{0, 0, 300, 200}
@(private = "file")
BASE :: Placement{gap = 4, inset = 8}

@(test)
place_hand_values :: proc(t: ^testing.T) {
	Row :: struct {anchor: Rect, want: [2]f64, safe: Rect, p: Placement, got: Placed}
	with :: proc(side := Side.Below, align := Align.Start, flip := Flip.To_Fit, scale := f64(0)) -> Placement {
		return {side = side, align = align, flip = flip, gap = 4, inset = 8, scale = scale}
	}
	rows := []Row {
		{{100, 20, 40, 20}, {80, 60}, AREA, with(), {{100, 44, 80, 60}, .Below, .Preferred}},
		{{100, 20, 40, 20}, {80, 60}, AREA, with(align = .Center), {{80, 44, 80, 60}, .Below, .Preferred}},
		{{100, 20, 40, 20}, {80, 60}, AREA, with(align = .End), {{60, 44, 80, 60}, .Below, .Preferred}},
		{{100, 20, 40, 20}, {80, 60}, AREA, with(side = .Left), {{16, 20, 80, 60}, .Left, .Preferred}},
		{{280, 20, 20, 20}, {80, 60}, AREA, with(side = .Right), {{196, 20, 80, 60}, .Left, .Flipped}},
		{{100, 150, 40, 20}, {80, 60}, AREA, with(), {{100, 86, 80, 60}, .Above, .Flipped}},
		{{100, 150, 40, 20}, {80, 60}, AREA, with(flip = .Never), {{100, 132, 80, 60}, .Below, .Clamped}},
		{{100, 90, 40, 20}, {80, 120}, AREA, with(), {{100, 72, 80, 120}, .Below, .Clamped}},
		{{100, 90, 40, 20}, {80, 120}, AREA, with(flip = .Always), {{100, 8, 80, 120}, .Above, .Clamped}},
		{{0, 0, 10, 10}, {500, 500}, AREA, with(), {{8, 8, 284, 184}, .Below, .Clamped}},
		{{-500, -500, 10, 10}, {80, 60}, AREA, with(), {{8, 8, 80, 60}, .Below, .Clamped}},
		{{100.3, 50.2, 20.1, 10}, {41, 30}, AREA, with(align = .Center, scale = 1), {{90, 65, 41, 30}, .Below, .Preferred}},
		{{100.3, 50.2, 20.1, 10}, {41, 30}, AREA, with(align = .Center, scale = 2), {{89.5, 64.5, 41, 30}, .Below, .Preferred}},
		{{100, 20, 40, 20}, {80, 60}, {0.3, 0.3, 120, 99.5}, {scale = 2}, {{40, 39.5, 80, 60}, .Below, .Clamped}},
	}
	for r, i in rows {
		got, ok := place(r.anchor, r.want, r.safe, r.p)
		testing.expectf(t, ok && got == r.got, "row %d: got %v %v, want %v", i, got, ok, r.got)
	}
	// Exact points: the one row that is not a binary fraction, tolerance 1e-9.
	got, ok := place({100.3, 50.2, 20.1, 10}, {41, 30}, AREA, with(align = .Center))
	testing.expectf(t, ok && near(got.rect, {89.85, 64.2, 41, 30}, 1e-9) && got.side == .Below && got.fit == .Preferred,
		"exact points: %v", got)
}

@(private = "file")
near :: proc(a, b: Rect, tol: f64) -> bool {
	return math.abs(a.x - b.x) <= tol && math.abs(a.y - b.y) <= tol && math.abs(a.w - b.w) <= tol && math.abs(a.h - b.h) <= tol
}

@(private = "file")
STARTS :: [6]int{-30, 0, 8, 40, 90, 120}
@(private = "file")
WIDTHS :: [2]int{0, 10}
@(private = "file")
ENDS :: [2]int{60, 100}
@(private = "file")
WANTS :: [4]int{1, 20, 52, 200}

// Compares public `place` at scale 1 with the integer rows of popup/Place.lean.
@(test)
place_rows_match_lean :: proc(t: ^testing.T) {
	path := os.get_env_alloc("POPUP_PLACE_ORACLE", context.temp_allocator)
	if !testing.expect(t, len(path) > 0, "POPUP_PLACE_ORACLE is not set") {return}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if !testing.expectf(t, err == nil, "place oracle %s is unreadable: %v", path, err) {return}
	rows := make(map[string]string, context.temp_allocator)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if line == "" {continue}
		sep := strings.index(line, " | ")
		if !testing.expectf(t, strings.has_prefix(line, "ROW ") && sep > 4, "malformed row %q", line) {return}
		key := line[4:sep]
		if !testing.expectf(t, key not_in rows, "duplicate place key %q", key) {return}
		rows[key] = line[sep + 3:]
	}
	checked, bad := 0, 0
	compare :: proc(t: ^testing.T, rows: ^map[string]string, key, got: string, checked, bad: ^int) {
		want, ok := rows[key]
		if !ok {
			bad^ += 1
			if bad^ <= 5 {testing.expectf(t, false, "missing place key %q", key)}
			return
		}
		checked^ += 1
		delete_key(rows, key)
		if want != got {
			bad^ += 1
			if bad^ <= 5 {testing.expectf(t, false, "place mismatch key=%q lean=%q odin=%q", key, want, got)}
		}
	}
	LO :: 8
	CROSS :: 1000
	for a0 in STARTS {
		for width in WIDTHS {
			for hi in ENDS {
				for want in WANTS {
					a1 := a0 + width
					first: string
					for gap in ([2]int{0, 4}) {
						for after in 0 ..< 2 {
							for flip in 0 ..< 3 {
								key := fmt.tprintf("main a0=%d a1=%d lo=%d hi=%d want=%d gap=%d after=%d flip=%d",
									a0, a1, LO, hi, want, gap, after, flip)
								// The same row holds for Below/Above and for Right/Left.
								for vertical in ([2]bool{true, false}) {
									anchor := Rect{20, f64(a0), 10, f64(width)}
									safe := Rect{0, 0, CROSS, f64(hi + LO)}
									size := [2]f64{10, f64(want)}
									side := Side.Below if after == 1 else Side.Above
									if !vertical {
										anchor = {f64(a0), 20, f64(width), 10}
										safe = {0, 0, f64(hi + LO), CROSS}
										size = {f64(want), 10}
										side = .Right if after == 1 else .Left
									}
									p := Placement{side = side, flip = Flip(flip), gap = f64(gap), inset = LO, scale = 1}
									got, ok := place(anchor, size, safe, p)
									if !testing.expectf(t, ok, "%s refused", key) {return}
									pos := got.rect.y if vertical else got.rect.x
									length := got.rect.h if vertical else got.rect.w
									used_after := got.side == .Below || got.side == .Right
									row := fmt.tprintf("pos=%d size=%d after=%d fit=%d",
										int(pos), int(length), int(used_after), int(got.fit))
									if vertical {
										first = row
										compare(t, &rows, key, row, &checked, &bad)
									} else if row != first {
										bad += 1
										if bad <= 5 {testing.expectf(t, false, "axes differ for %q: %q and %q", key, first, row)}
									}
								}
							}
						}
					}
					for align in 0 ..< 3 {
						key := fmt.tprintf("cross a0=%d a1=%d lo=%d hi=%d want=%d align=%d", a0, a1, LO, hi, want, align)
						anchor := Rect{f64(a0), 500, f64(width), 10}
						got, ok := place(anchor, {f64(want), 10}, {0, 0, f64(hi + LO), CROSS},
							{align = Align(align), inset = LO, scale = 1})
						if !testing.expectf(t, ok, "%s refused", key) {return}
						compare(t, &rows, key, fmt.tprintf("pos=%d size=%d", int(got.rect.x), int(got.rect.w)), &checked, &bad)
					}
				}
			}
		}
	}
	for key in rows {
		bad += 1
		if bad <= 5 {testing.expectf(t, false, "unexpected place key %q", key)}
	}
	testing.expectf(t, bad == 0 && checked == 1440, "checked %d, bad %d", checked, bad)
}

@(private = "file")
popover :: proc(a: Rect, width, top_edge, height, w, h: f64) -> (o: Rect, ok: bool) {
	slide :: proc(at, low, high, size: f64) -> f64 {return max(low + 10, min(at, high - 10 - size))}
	if !(width > 20) || !(height - top_edge > 20) {return {}, false}
	o.w, o.h = min(w, width - 20), min(h, height - top_edge - 20)
	o.x = slide(a.x + a.w / 2 - o.w / 2, 0, width, o.w)
	above := a.y - 6
	if above - o.h >= top_edge + 10 && above <= height - 10 {
		o.y = above - o.h
	} else {
		o.y = slide(a.y + a.h + 6, top_edge, height, o.h)
	}
	return o, true
}

@(private = "file")
library_menu :: proc(a: Rect, ww, wh, width, height: f64) -> Rect {
	w, h := min(ww, width - 16), min(wh, height - 16)
	x := clamp(a.x, 8, width - 8 - w)
	below, above := a.y + a.h + 4, a.y - 4 - h
	y := clamp(below, 8, height - 8 - h)
	if below >= 8 && below + h <= height - 8 {
		y = below
	} else if above >= 8 && above + h <= height - 8 {
		y = above
	}
	return {x, y, w, h}
}

@(private = "file")
bento :: proc(a: Rect, ww, h, width, height: f64) -> Rect {
	w := min(ww, width)
	y := a.y + a.h + 4
	if y + h > height {y = a.y - h - 4}
	return {clamp(a.x, 0, max(width - w, 0)), clamp(y, 0, max(height - h, 0)), w, h}
}

@(private = "file")
chart :: proc(a: Rect, w, h: f64, b: Rect, margin, gap: f64) -> Rect {
	x := a.x + a.w + gap
	if x + w > b.x + b.w - margin {x = a.x - gap - w}
	return {clamp(x, b.x + margin, max(b.x + b.w - margin - w, b.x + margin)),
		clamp(a.y, b.y + margin, max(b.y + b.h - margin - h, b.y + margin)), w, h}
}

@(private = "file")
rust_more :: proc(a: Rect, width, height: f64) -> (Rect, Side, Fit) {
	w, h := min(420, width - 24), min(560, height - 24)
	right := a.x + a.w + 10
	x, side, fit := right, Side.Right, Fit.Preferred
	if right + w + 12 <= width {
	} else if a.x - 10 - w >= 12 {
		x, side, fit = a.x - 10 - w, .Left, .Flipped
	} else {
		fit = .Clamped
	}
	return {clamp(x, 12, width - w - 12), clamp(a.y, 12, height - h - 12), w, h}, side, fit
}

@(test)
place_matches_consumer_rules :: proc(t: ^testing.T) {
	rand.reset(12345)
	pick :: proc(lo, hi: int, q: f64) -> f64 {return f64(lo + rand.int_max(hi - lo)) * q}
	CASES :: 40000
	bad: [5]int
	compared: [5]int
	fits_seen: [3]int
	for i in 0 ..< CASES {
		q := 1.0 if i % 2 == 0 else 0.25
		a := Rect{pick(-400, 1600, q), pick(-400, 1600, q), pick(0, 300, q), pick(0, 300, q)}
		width, height := pick(10, 1300, q), pick(10, 1300, q)
		ww, wh := pick(1, 500, q), pick(1, 500, q)
		top_edge := pick(0, 60, q)

		want_rect, want_ok := popover(a, width, top_edge, height, ww, wh)
		got: Placed
		got_ok: bool
		if height >= top_edge {
			got, got_ok = place(a, {ww, wh}, {0, top_edge, width, height - top_edge},
				{side = .Above, align = .Center, flip = .Always, gap = 6, inset = 10})
		}
		compared[0] += 1
		if want_ok != got_ok || (want_ok && !near(want_rect, got.rect, 1e-9)) {bad[0] += 1}
		if got_ok {fits_seen[int(got.fit)] += 1}

		if width >= 200 && height >= 200 {
			g, ok := place(a, {ww, wh}, {0, 0, width, height}, {gap = 4, inset = 8, min_room = {184, 184}})
			compared[1] += 1
			if !ok || !near(library_menu(a, ww, wh, width, height), g.rect, 1e-9) {bad[1] += 1}
			// Rust checks one bound per side, so it agrees only for anchors reaching the safe area.
			if a.x + a.w + 10 >= 12 && a.x - 10 <= width - 12 {
				x, side, fit := rust_more(a, width, height)
				m, mok := place(a, {420, 560}, {0, 0, width, height}, {side = .Right, gap = 10, inset = 12})
				compared[4] += 1
				if !mok || !near(x, m.rect, 1e-9) || side != m.side || fit != m.fit {bad[4] += 1}
			}
		}
		if wh <= height {
			g, ok := place(a, {ww, wh}, {0, 0, width, height}, {gap = 4, flip = .Always})
			compared[2] += 1
			if !ok || !near(bento(a, ww, wh, width, height), g.rect, 1e-9) {bad[2] += 1}
		}
		b := Rect{pick(-50, 50, q), pick(-50, 50, q), width, height}
		if ww <= width - 16 && wh <= height - 16 {
			g, ok := place(a, {ww, wh}, b, {side = .Right, gap = 6, inset = 8, flip = .Always})
			compared[3] += 1
			if !ok || !near(chart(a, ww, wh, b, 8, 6), g.rect, 1e-9) {bad[3] += 1}
		}
	}
	testing.expectf(t, bad == {}, "mismatches per rule %v", bad)
	for n in compared {testing.expectf(t, n >= 1000, "too few compared cases %v", compared)}
	testing.expectf(t, fits_seen.x > 100 && fits_seen.y > 100 && fits_seen.z > 100, "fits %v", fits_seen)
}

@(test)
place_refuses_bad_input :: proc(t: ^testing.T) {
	Input :: struct {anchor: Rect, want: [2]f64, safe: Rect, p: Placement}
	good := Input{{100, 20, 40, 20}, {80, 60}, AREA, BASE}
	call :: proc(v: Input) -> (Placed, bool) {return place(v.anchor, v.want, v.safe, v.p)}
	refused :: proc(t: ^testing.T, v: Input, label: string, loc := #caller_location) {
		got, ok := call(v)
		testing.expectf(t, !ok && got == Placed{}, "%s: %v %v", label, got, ok, loc = loc)
	}
	_, ok := call(good)
	testing.expect(t, ok)

	nan, inf := math.nan_f64(), math.inf_f64(1)
	for value in ([3]f64{nan, inf, -inf}) {
		for field in 0 ..< 15 {
			v := good
			switch field {
			case 0: v.anchor.x = value
			case 1: v.anchor.y = value
			case 2: v.anchor.w = value
			case 3: v.anchor.h = value
			case 4: v.want.x = value
			case 5: v.want.y = value
			case 6: v.safe.x = value
			case 7: v.safe.y = value
			case 8: v.safe.w = value
			case 9: v.safe.h = value
			case 10: v.p.gap = value
			case 11: v.p.inset = value
			case 12: v.p.min_room.x = value
			case 13: v.p.min_room.y = value
			case 14: v.p.scale = value
			}
			refused(t, v, fmt.tprintf("field %d = %v", field, value))
		}
	}
	for field in 0 ..< 12 {
		v := good
		switch field {
		case 0: v.anchor.w = -1
		case 1: v.anchor.h = -1
		case 2: v.safe.w = -1
		case 3: v.safe.h = -1
		case 4: v.p.gap = -1
		case 5: v.p.inset = -1
		case 6: v.p.min_room.x = -1
		case 7: v.p.min_room.y = -1
		case 8: v.want.x = 0
		case 9: v.want.y = -1
		case 10: v.anchor.x = 2 * f64(1 << 30)
		case 11: v.want.x, v.p.scale = f64(1 << 30), 2
		}
		refused(t, v, fmt.tprintf("negative or out of range %d", field))
	}
	for scale in ([3]f64{-1, 0.2, 17}) {
		v := good
		v.p.scale = scale
		refused(t, v, fmt.tprintf("scale %v", scale))
	}
	v := good
	v.p.inset = 100
	refused(t, v, "no room")
	v = good
	v.p.min_room = {285, 0}
	refused(t, v, "min_room x one too large")
	v.p.min_room = {0, 185}
	refused(t, v, "min_room y one too large")
	v.p.min_room = {284, 184}
	_, ok = call(v)
	testing.expect(t, ok, "min_room equal to the room succeeds")
	testing.expect(t, !contains({0, 0, 10, 10}, nan, 1) && !contains({0, 0, 10, 10}, 1, nan))
	testing.expect(t, contains({0, 0, 10, 10}, 0, 0) && !contains({0, 0, 10, 10}, 10, 0) && !contains({0, 0, 10, 10}, 0, 10))
}

@(test)
place_holds_at_every_scale :: proc(t: ^testing.T) {
	rand.reset(424242)
	pick :: proc(lo, hi: int) -> f64 {return f64(lo + rand.int_max(hi - lo)) * 0.25}
	Z :: 1e-6
	bad, placed_count, clear_count := 0, 0, 0
	for _ in 0 ..< 1500 {
		a := Rect{pick(-1600, 6400), pick(-1600, 6400), pick(0, 1200), pick(0, 1200)}
		want := [2]f64{pick(1, 2000), pick(1, 2000)}
		b := Rect{pick(-200, 200), pick(-200, 200), pick(100, 5200), pick(100, 5200)}
		for s in ([5]f64{0, 1, 1.5, 2, 3}) {
			for side in Side {
				for align in Align {
					for flip in Flip {
						g, ok := place(a, want, b, {side = side, align = align, flip = flip, gap = 6, inset = 8, scale = s})
						if !ok {continue}
						placed_count += 1
						r := g.rect
						if r.x < b.x + 8 - Z || r.y < b.y + 8 - Z || r.x + r.w > b.x + b.w - 8 + Z ||
						   r.y + r.h > b.y + b.h - 8 + Z || !(r.w > 0 && r.h > 0) {
							bad += 1
						}
						if g.fit != .Clamped {
							clear_count += 1
							switch g.side {
							case .Below: if r.y < a.y + a.h + 6 - Z {bad += 1}
							case .Above: if r.y + r.h > a.y - 6 + Z {bad += 1}
							case .Right: if r.x < a.x + a.w + 6 - Z {bad += 1}
							case .Left: if r.x + r.w > a.x - 6 + Z {bad += 1}
							}
						}
						if s != 0 {
							for v in ([4]f64{r.x, r.y, r.w, r.h}) {
								if math.abs(v * s - math.round(v * s)) > Z {bad += 1}
							}
						}
					}
				}
			}
		}
	}
	testing.expectf(t, bad == 0, "%d violations", bad)
	testing.expectf(t, placed_count > 10000 && clear_count > 1000, "placed %d clear %d", placed_count, clear_count)
}
