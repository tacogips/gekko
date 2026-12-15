#+test
package state

// Portable tests of the media extension: image pairs, the aggregate byte budget, the
// separate tooltip limit and malformed descriptors. Large fixtures live on the heap
// (worker thread stacks are small) and share one zero-filled backing store, so each
// member is an independent slice of it.

import "core:testing"

BACKING :: 9 * 1024 * 1024

new_backing :: proc() -> []u8 {
	return make([]u8, BACKING)
}

member :: proc(b: []u8, w, h: u32, scale: f64, template := false) -> Icon {
	return Icon{width = w, height = h, scale = scale, pixels = b[:int(w) * int(h) * 4], template = template}
}

pair_of :: proc(b: []u8, w, h: u32, template := false) -> Image_Pair {
	return Image_Pair{one = member(b, w, h, 1, template), two = member(b, 2 * w, 2 * h, 2, template)}
}

accepted :: proc(s: Spec) -> bool {
	p := new(Plan)
	defer free(p)
	return validate_spec(s, p)
}

action_rows :: proc(n: int, images: Image_Pair, first_id: u64 = 1, enabled := false) -> []Row {
	rows := make([]Row, n)
	for i in 0 ..< n {
		rows[i] = Row{kind = .Action, id = first_id + u64(i), title = "x", enabled = enabled, images = images}
	}
	return rows
}

// ---- tooltip -------------------------------------------------------------------------

@(test)
tooltip_limits :: proc(t: ^testing.T) {
	tip :: proc(tt: ^testing.T, n: int, tail: []u8, want: bool, what: string) {
		b := make([]u8, n)
		defer delete(b)
		for i in 0 ..< n {
			b[i] = 'a'
		}
		copy(b[n - len(tail):], tail)
		testing.expectf(tt, valid_tooltip(string(b)) == want, "%s: tooltip of %d bytes", what, n)
		testing.expectf(tt, accepted(Spec{tooltip = string(b)}) == want, "%s: spec with tooltip of %d bytes", what, n)
		// The title and label bound never moves.
		if n > MAX_STRING {
			testing.expectf(tt, !valid_string(string(b)), "%s: %d bytes as a title", what, n)
		}
	}
	tip(t, 0, nil, true, "empty")
	tip(t, 1, nil, true, "one")
	// The contract limit is pinned as a literal so changing the constant cannot move the tests.
	tip(t, 16383, nil, true, "16383")
	tip(t, 16384, nil, true, "16384")
	tip(t, 16385, nil, false, "16385")
	tip(t, 32768, nil, false, "double")
	// A complete final scalar exactly at the limit; incomplete or invalid ones are rejected.
	tip(t, 16384, {0xC3, 0xA9}, true, "two-byte scalar ends at the limit")
	tip(t, 16384, {0xE2, 0x9C, 0x93}, true, "three-byte scalar ends at the limit")
	tip(t, 16384, {0xF0, 0x9F, 0x98, 0x80}, true, "four-byte scalar ends at the limit")
	tip(t, 16385, {0xF0, 0x9F, 0x98, 0x80}, false, "scalar crossing the limit")
	tip(t, 16384, {0xC3}, false, "incomplete two-byte scalar")
	tip(t, 16384, {0xF0, 0x9F, 0x98}, false, "incomplete four-byte scalar")
	tip(t, 16384, {0x80}, false, "stray continuation")
	tip(t, 16384, {0xC3, 0x28}, false, "invalid continuation")
	tip(t, 16384, {0xC0, 0x80}, false, "overlong")
	tip(t, 16384, {0xED, 0xA0, 0x80}, false, "surrogate")
	tip(t, 16384, {0}, false, "NUL last")
	tip(t, 16384, {0, 'a'}, false, "NUL second to last")
	tip(t, 16384, {'a', 0, 'a', 'a'}, false, "NUL near the end")
	tip(t, MAX_STRING + 1, nil, true, "1025")
	// The required multibyte fixture: 15,950 bytes of two-byte scalars.
	fixture := make([]u8, 15950)
	defer delete(fixture)
	for i := 0; i < len(fixture); i += 2 {
		fixture[i], fixture[i + 1] = 0xC3, 0xA9
	}
	testing.expect(t, valid_tooltip(string(fixture)))
	testing.expect(t, accepted(Spec{tooltip = string(fixture)}))
	testing.expect(t, !valid_string(string(fixture)))
	// NUL and malformed UTF-8 anywhere, not only near the limit.
	testing.expect(t, !valid_tooltip("a\x00b"))
	testing.expect(t, !valid_tooltip("\xff"))
	// Titles and labels keep their own bound.
	buf := make([]u8, MAX_STRING + 1)
	defer delete(buf)
	for i in 0 ..< len(buf) {
		buf[i] = 'a'
	}
	testing.expect(t, valid_string(string(buf[:MAX_STRING])))
	testing.expect(t, !valid_string(string(buf)))
	testing.expect(t, !accepted(Spec{title = string(buf)}))
	testing.expect(t, !accepted(Spec{sections = []Section{{[]Row{act(1, string(buf))}}}}))
}

// ---- malformed descriptors -------------------------------------------------------------

@(test)
forged_descriptors :: proc(t: ^testing.T) {
	storage: [64]u8
	live := int(uintptr(&storage[0]))
	// The helper itself.
	testing.expect(t, slice_span_ok(0, nil, 24))
	testing.expect(t, slice_span_ok(1, &storage[0], 1))
	testing.expect(t, !slice_span_ok(-1, &storage[0], 1))
	testing.expect(t, !slice_span_ok(-1, nil, 1))
	testing.expect(t, !slice_span_ok(1, nil, 1))
	testing.expect(t, !slice_span_ok(max(int), &storage[0], 24))
	testing.expect(t, !slice_span_ok(1, rawptr(~uintptr(0) - 3), 8)) // end wraps
	testing.expect(t, !slice_span_ok(1, &storage[0], 0))

	// Strings.
	raw := [2]int{0, 5}
	testing.expect(t, !valid_string(transmute(string)raw))
	raw = [2]int{live, -1}
	testing.expect(t, !valid_string(transmute(string)raw))
	raw = [2]int{0, -1}
	testing.expect(t, !valid_tooltip(transmute(string)raw))
	raw = [2]int{live, 0}
	testing.expect(t, valid_string(transmute(string)raw)) // a zero count never reads
	forged_title := [2]int{0, 3}
	testing.expect(t, !accepted(Spec{title = transmute(string)forged_title}))
	testing.expect(t, !accepted(Spec{tooltip = transmute(string)forged_title}))
	p := new(Plan)
	defer free(p)
	forged_label := Row{kind = .Action, id = 1, title = transmute(string)forged_title}
	testing.expect(t, !normalize([]Section{{[]Row{forged_label}}}, p))
	// A separator with a forged title is not empty either.
	forged_sep := Row{kind = .Separator, title = transmute(string)forged_title}
	testing.expect(t, !normalize([]Section{{[]Row{act(1), forged_sep, act(2)}}}, p))

	// A string whose end wraps the address space is rejected before any byte is read.
	wrap := ~uintptr(0) - 3
	raw = [2]int{int(wrap), 8}
	testing.expect(t, !valid_string(transmute(string)raw))
	testing.expect(t, !valid_tooltip(transmute(string)raw))
	testing.expect(t, !accepted(Spec{title = transmute(string)raw}))
	testing.expect(t, !accepted(Spec{tooltip = transmute(string)raw}))
	wrap_label := Row{kind = .Action, id = 1, title = transmute(string)raw}
	testing.expect(t, !normalize([]Section{{[]Row{wrap_label}}}, p))
	testing.expect_value(t, p.n, 0)

	// Sections and rows.
	sraw := [2]int{0, 1}
	testing.expect(t, !normalize(transmute([]Section)sraw, p))
	testing.expect_value(t, p.n, 0)
	sraw = [2]int{live, -1}
	testing.expect(t, !normalize(transmute([]Section)sraw, p))
	sraw = [2]int{-8, 1} // the span of one element wraps the address space
	testing.expect(t, !normalize(transmute([]Section)sraw, p))
	sraw = [2]int{live, max(int)}
	testing.expect(t, !normalize(transmute([]Section)sraw, p))
	testing.expect(t, !accepted(Spec{sections = transmute([]Section)sraw}))
	rraw := [2]int{0, 2}
	testing.expect(t, !normalize([]Section{{transmute([]Row)rraw}}, p))
	rraw = [2]int{live, -3}
	testing.expect(t, !normalize([]Section{{transmute([]Row)rraw}}, p))
	rraw = [2]int{-8, 1}
	testing.expect(t, !normalize([]Section{{transmute([]Row)rraw}}, p))
	// A bad second section after a good first one clears the plan.
	good := []Row{act(1)}
	rraw = [2]int{0, 1}
	testing.expect(t, !normalize([]Section{{good}, {transmute([]Row)rraw}}, p))
	testing.expect_value(t, p.n, 0)
	testing.expect_value(t, p.rows[0].title, "")
	testing.expect(t, pair_absent(p.rows[0].images))
	testing.expect(t, !accepted(Spec{sections = []Section{{good}, {transmute([]Row)rraw}}}))

	// Pixel storage.
	b := new_backing()
	defer delete(b)
	ok_icon := member(b, 2, 2, 2)
	testing.expect(t, valid_icon(ok_icon))
	praw := [2]int{0, 16}
	ic := ok_icon
	ic.pixels = transmute([]u8)praw
	testing.expect(t, !valid_icon(ic))
	praw = [2]int{live, -16}
	ic.pixels = transmute([]u8)praw
	testing.expect(t, !valid_icon(ic))
	praw = [2]int{0, -16}
	ic.pixels = transmute([]u8)praw
	testing.expect(t, !valid_icon(ic))
	testing.expect(t, !icon_absent(ic))
	pair := pair_of(b, 2, 2)
	pair.two.pixels = transmute([]u8)praw
	testing.expect(t, !accepted(Spec{images = pair}))
	pair = pair_of(b, 2, 2)
	praw = [2]int{0, 16}
	pair.one.pixels = transmute([]u8)praw
	testing.expect(t, !accepted(Spec{images = pair}))
	// Row pixel storage.
	row := Row{kind = .Action, id = 1, title = "x", images = pair_of(b, 2, 2)}
	row.images.two.pixels = transmute([]u8)praw
	testing.expect(t, !normalize([]Section{{[]Row{row}}}, p))
	testing.expect_value(t, p.n, 0)
	testing.expect_value(t, p.rows[0].title, "")
	testing.expect(t, pair_absent(p.rows[0].images))
	// Pixel slices whose end wraps, in the legacy icon and in both pair members.
	praw = [2]int{int(wrap), 8}
	ic = ok_icon
	ic.pixels = transmute([]u8)praw
	testing.expect(t, !valid_icon(ic))
	pair = pair_of(b, 2, 2)
	pair.one.pixels = transmute([]u8)praw
	testing.expect(t, !accepted(Spec{images = pair}))
	pair = pair_of(b, 2, 2)
	pair.two.pixels = transmute([]u8)praw
	testing.expect(t, !accepted(Spec{images = pair}))
	row.images = pair
	testing.expect(t, !normalize([]Section{{[]Row{row}}}, p))
	testing.expect_value(t, p.n, 0)
}

// ---- icon_length and the legacy rules ----------------------------------------------------

@(test)
icon_length_and_legacy :: proc(t: ^testing.T) {
	testing.expect_value(t, icon_length(1, 1), u64(4))
	testing.expect_value(t, icon_length(512, 512), u64(1048576))
	testing.expect_value(t, icon_length(4096, 512), u64(8388608))
	testing.expect_value(t, icon_length(0, 7), u64(0))
	for dims in ([?][2]u32{{4097, 1}, {1, 513}, {0xFFFF_FFFF, 0xFFFF_FFFF}, {0xFFFF_FFFF, 1}, {1, 0xFFFF_FFFF}, {4097, 513}}) {
		testing.expect_value(t, icon_length(dims[0], dims[1]), U64_MAX)
	}
	b := new_backing()
	defer delete(b)
	// Legacy icons keep the 512 bound and the fractional scale rules.
	testing.expect(t, valid_icon(member(b, 512, 512, 8)))
	testing.expect(t, valid_icon(member(b, 3, 2, 1.5, true)))
	testing.expect(t, valid_icon(member(b, 3, 2, 1.0000000000000002)))
	testing.expect(t, !valid_icon(member(b, 513, 1, 2)))
	testing.expect(t, !valid_icon(member(b, 1, 513, 2)))
	testing.expect(t, !valid_icon(member(b, 2, 2, 0.9999999999999999)))
	testing.expect(t, !valid_icon(member(b, 2, 2, 8.000000000000002)))
	testing.expect(t, accepted(Spec{icon = member(b, 3, 2, 1.5)}))
	testing.expect(t, !accepted(Spec{icon = member(b, 3, 2, 9)}))
	// Absence is the exact zero value and needs no pixels.
	testing.expect(t, icon_absent(Icon{}))
	testing.expect(t, !icon_absent(Icon{pixels = b[:0]}))
	testing.expect(t, !icon_absent(Icon{scale = transmute(f64)(u64(1) << 63)}))
	testing.expect(t, pair_absent(Image_Pair{}))
	testing.expect(t, !pair_absent(Image_Pair{two = member(b, 2, 2, 2)}))
}

// ---- pairs --------------------------------------------------------------------------------

@(test)
pair_rules :: proc(t: ^testing.T) {
	b := new_backing()
	defer delete(b)
	row_spec :: proc(images: Image_Pair) -> Spec {
		rows := make([]Row, 1)
		rows[0] = Row{kind = .Action, id = 1, title = "x", images = images}
		secs := make([]Section, 1)
		secs[0] = Section{rows}
		return Spec{sections = secs}
	}
	free_spec :: proc(s: Spec) {
		for sec in s.sections {
			delete(sec.rows)
		}
		delete(s.sections)
	}
	both :: proc(tt: ^testing.T, images: Image_Pair, strip_ok, row_ok: bool, what: string) {
		testing.expectf(tt, accepted(Spec{images = images}) == strip_ok, "strip: %s", what)
		s := row_spec(images)
		defer free_spec(s)
		testing.expectf(tt, accepted(s) == row_ok, "row: %s", what)
	}
	// Minimum and exact axis maxima per destination.
	both(t, pair_of(b, 1, 1), true, true, "1x1 and 2x2")
	both(t, pair_of(b, 1, 1, true), true, true, "template 1x1")
	both(t, pair_of(b, 2048, 256), true, false, "largest strip, too large for a row")
	both(t, pair_of(b, 256, 256), true, true, "largest menu pair")
	both(t, pair_of(b, 2048, 1), true, false, "widest strip, thin")
	both(t, pair_of(b, 1, 256), true, true, "tallest, thin")
	both(t, pair_of(b, 256, 1), true, true, "widest menu, thin")
	// One above the maximum on each axis, and one below.
	both(t, pair_of(b, 2049, 1), false, false, "strip one wide")
	both(t, pair_of(b, 1, 257), false, false, "strip one high")
	both(t, pair_of(b, 257, 1), true, false, "menu one wide")
	both(t, pair_of(b, 1, 257), false, false, "menu one high")
	both(t, pair_of(b, 2047, 255), true, false, "just below the strip maxima")
	both(t, pair_of(b, 255, 255), true, true, "just below the menu maxima")
	// Odd first dimensions double exactly.
	both(t, pair_of(b, 3, 5), true, true, "odd 1x")
	one_odd := pair_of(b, 3, 5)
	one_odd.two = member(b, 7, 10, 2)
	both(t, one_odd, false, false, "second width 2w+1")
	one_odd.two = member(b, 6, 11, 2)
	both(t, one_odd, false, false, "second height 2h+1")
	one_odd.two = member(b, 5, 10, 2)
	both(t, one_odd, false, false, "second width short")
	// Independent width and height mismatch.
	wide := pair_of(b, 4, 4)
	wide.two = member(b, 8, 9, 2)
	both(t, wide, false, false, "height mismatch only")
	wide.two = member(b, 9, 8, 2)
	both(t, wide, false, false, "width mismatch only")
	wide.two = member(b, 4, 4, 2)
	both(t, wide, false, false, "second not doubled")
	wide.two = member(b, 16, 16, 2)
	both(t, wide, false, false, "second quadrupled")
	// Swapped siblings.
	good := pair_of(b, 4, 3)
	both(t, Image_Pair{one = good.two, two = good.one}, false, false, "swapped")
	// Scales: exact bits only.
	scales := [?]f64{
		0,
		1.5,
		2,
		0.5,
		transmute(f64)(SCALE_ONE_BITS + 1),
		transmute(f64)(SCALE_ONE_BITS - 1),
		transmute(f64)(SCALE_TWO_BITS + 1),
		transmute(f64)(SCALE_TWO_BITS - 1),
		transmute(f64)u64(0x7FF8_0000_0000_0000), // NaN
		transmute(f64)u64(0x7FF0_0000_0000_0000), // +inf
		transmute(f64)u64(0xFFF0_0000_0000_0000), // -inf
		transmute(f64)u64(0x8000_0000_0000_0000), // -0
		-1,
		-2,
	}
	for sc in scales {
		p := pair_of(b, 4, 3)
		p.one.scale = sc
		if sc != 1 {
			both(t, p, false, false, "first scale")
		}
		p = pair_of(b, 4, 3)
		p.two.scale = sc
		if sc != 2 {
			both(t, p, false, false, "second scale")
		}
	}
	same := pair_of(b, 4, 3)
	same.one.scale = 2
	both(t, same, false, false, "both 2.0")
	same.two.scale = 1
	both(t, same, false, false, "2.0 then 1.0")
	same = pair_of(b, 4, 3)
	same.two.scale = 1
	both(t, same, false, false, "both 1.0")
	// Template flags must match; either value is accepted when equal.
	tm := pair_of(b, 4, 3)
	tm.one.template = true
	both(t, tm, false, false, "template only on 1x")
	tm = pair_of(b, 4, 3)
	tm.two.template = true
	both(t, tm, false, false, "template only on 2x")
	both(t, pair_of(b, 4, 3, true), true, true, "template on both")
	// A missing sibling, in either order.
	both(t, Image_Pair{one = good.one}, false, false, "missing 2x")
	both(t, Image_Pair{two = good.two}, false, false, "missing 1x")
	// Noncanonical empties.
	both(t, Image_Pair{}, true, true, "canonical absence")
	both(t, Image_Pair{one = good.one, two = Icon{pixels = b[:0]}}, false, false, "non-nil empty storage")
	both(t, Image_Pair{one = Icon{template = true}, two = good.two}, false, false, "template-only member")
	both(t, Image_Pair{one = good.one, two = Icon{scale = transmute(f64)u64(0x8000_0000_0000_0000)}}, false, false, "negative zero scale")
	both(t, Image_Pair{one = Icon{width = 1}}, false, false, "dimension only")
	both(t, Image_Pair{one = Icon{height = 1}}, false, false, "height only")
	both(t, Image_Pair{two = Icon{pixels = b[:0]}}, false, false, "empty storage alone")
	// Lengths: nil, short, long, and u32 extremes.
	short := pair_of(b, 4, 3)
	short.one.pixels = b[:47]
	both(t, short, false, false, "short 1x")
	short = pair_of(b, 4, 3)
	short.two.pixels = b[:193]
	both(t, short, false, false, "long 2x")
	short = pair_of(b, 4, 3)
	short.two.pixels = nil
	both(t, short, false, false, "nil 2x data")
	short = pair_of(b, 4, 3)
	short.one.pixels = short.one.pixels[:0]
	both(t, short, false, false, "empty 1x data")
	extreme := pair_of(b, 4, 3)
	extreme.one.width, extreme.two.width = 0x8000_0000, 0xFFFF_FFFE
	both(t, extreme, false, false, "u32 extremes")
	extreme.one.width, extreme.one.height, extreme.two.width, extreme.two.height = 0x8000_0000, 0x8000_0000, 0, 0
	both(t, extreme, false, false, "u32 doubling wraps to zero")
	zero := pair_of(b, 4, 3)
	zero.one.width, zero.two.width = 0, 0
	both(t, zero, false, false, "zero widths")
}

@(test)
media_sources :: proc(t: ^testing.T) {
	b := new_backing()
	defer delete(b)
	strip := pair_of(b, 8, 4)
	legacy := member(b, 8, 4, 2)
	testing.expect(t, accepted(Spec{icon = legacy}))
	testing.expect(t, accepted(Spec{images = strip}))
	testing.expect(t, accepted(Spec{}))
	testing.expect(t, !accepted(Spec{icon = legacy, images = strip}), "both sources")
	// A bad unused field still rejects: the checker looks at both.
	bad := strip
	bad.two.scale = 3
	testing.expect(t, !accepted(Spec{images = bad}))
	testing.expect(t, !accepted(Spec{icon = member(b, 8, 4, 0.5), images = Image_Pair{}}))
	testing.expect(t, !accepted(Spec{icon = Icon{}, images = Image_Pair{one = strip.one}}))
	// Explicit separators carry nothing, not even a canonical pair's pieces.
	img := pair_of(b, 2, 2)
	for variant in 0 ..< 4 {
		sepr := Row{kind = .Separator}
		switch variant {
		case 0:
			sepr.images = img
		case 1:
			sepr.images.one = img.one
		case 2:
			sepr.images.two = img.two
		case 3:
			sepr.images.one = Icon{pixels = b[:0]}
		}
		variant_rows := []Row{act(1), sepr, act(2)}
		testing.expectf(t, !accepted(Spec{sections = []Section{{variant_rows}}}), "separator variant %d", variant)
	}
	rows := []Row{act(1), sep(), act(2)}
	testing.expect(t, accepted(Spec{sections = []Section{{rows}}}))
	// A row image on any action, enabled, checked or not; inserted separators stay bare.
	r1 := []Row {
		Row{kind = .Action, id = 1, title = "a", enabled = true, checked = true, images = img},
		Row{kind = .Action, id = 2, title = "b", images = img}, // repeated pair, aliased buffers
		sep(),
		Row{kind = .Action, id = 3, title = "c", enabled = true, images = pair_of(b, 8, 8, true)},
	}
	r2 := []Row{Row{kind = .Action, id = 4, title = "d", images = img}}
	p := new(Plan)
	defer free(p)
	spec := Spec{sections = []Section{{r1}, {r2}}, images = strip}
	testing.expect(t, validate_spec(spec, p))
	testing.expect_value(t, p.n, 6)
	want_kinds := [6]Row_Kind{.Action, .Action, .Separator, .Action, .Separator, .Action}
	want_ids := [6]u64{1, 2, 0, 3, 0, 4}
	for i in 0 ..< 6 {
		testing.expect_value(t, p.rows[i].kind, want_kinds[i])
		testing.expect_value(t, p.rows[i].id, want_ids[i])
		if want_kinds[i] == .Separator {
			testing.expect(t, pair_absent(p.rows[i].images))
		} else {
			testing.expect(t, !pair_absent(p.rows[i].images))
		}
	}
	testing.expect(t, raw_data(p.rows[0].images.one.pixels) == raw_data(img.one.pixels))
	testing.expect(t, raw_data(p.rows[3].images.two.pixels) == raw_data(r1[3].images.two.pixels))
	// A later row after a join with a bad pair rejects the whole spec and clears the plan.
	r2[0].images.two.scale = 4
	testing.expect(t, !validate_spec(spec, p))
	testing.expect_value(t, p.n, 0)
	testing.expect(t, pair_absent(p.rows[0].images))
	testing.expect_value(t, p.rows[0].title, "")
	// Standalone normalize accepts menu-only specs without any button image.
	testing.expect(t, !normalize([]Section{{r1}, {r2}}, p))
	testing.expect_value(t, p.n, 0)
	testing.expect_value(t, p.rows[0].title, "")
	testing.expect(t, pair_absent(p.rows[0].images))
	r2[0].images.two.scale = 2
	testing.expect(t, normalize([]Section{{r1}, {r2}}, p))
}

// ---- aggregate budget ----------------------------------------------------------------------

@(test)
image_budget :: proc(t: ^testing.T) {
	b := new_backing()
	defer delete(b)
	big := pair_of(b, 256, 256) // 262,144 + 1,048,576 = 1,310,720
	cost, present, ok := pair_cost(big, MAX_DIM, MAX_DIM)
	testing.expect(t, present && ok)
	testing.expect_value(t, cost, u64(1310720))
	cost, present, ok = pair_cost(pair_of(b, 2048, 256), MAX_STRIP_W, MAX_STRIP_H)
	testing.expect(t, present && ok)
	testing.expect_value(t, cost, u64(10485760))
	cost, _, _ = pair_cost(pair_of(b, 1, 1), MAX_DIM, MAX_DIM)
	testing.expect_value(t, cost, u64(20))
	testing.expect_value(t, MAX_IMAGE_BYTES, 16777216)
	rows := action_rows(14, big)
	defer delete(rows)

	// Twelve maximal menu pairs plus a 512 x 512 legacy icon fill 16 MiB exactly.
	legacy := member(b, 512, 512, 2)
	testing.expect(t, accepted(Spec{icon = legacy, sections = []Section{{rows[:12]}}}), "exact fill")
	// One column narrower succeeds.
	narrower := member(b, 511, 512, 2)
	testing.expect(t, accepted(Spec{icon = narrower, sections = []Section{{rows[:12]}}}), "legacy one column narrower")
	// A minimum pair on the exact-fill fixture exceeds by 20 bytes.
	rows[12] = Row{kind = .Action, id = 13, title = "min", images = pair_of(b, 1, 1)}
	testing.expect(t, !accepted(Spec{icon = legacy, sections = []Section{{rows[:13]}}}), "exact fill plus a minimum pair")
	testing.expect(t, accepted(Spec{icon = narrower, sections = []Section{{rows[:13]}}}), "narrower legacy leaves room for the minimum pair")
	rows[12] = Row{kind = .Action, id = 13, title = "big", images = big}
	// Twelve versus thirteen maximal rows alone.
	testing.expect(t, accepted(Spec{sections = []Section{{rows[:12]}}}))
	testing.expect(t, !accepted(Spec{sections = []Section{{rows[:13]}}}))
	// The same standalone through normalize.
	p := new(Plan)
	defer free(p)
	testing.expect(t, normalize([]Section{{rows[:12]}}, p))
	testing.expect(t, !normalize([]Section{{rows[:13]}}, p))
	testing.expect_value(t, p.n, 0)
	testing.expect_value(t, p.rows[0].title, "")
	testing.expect(t, pair_absent(p.rows[0].images))

	// A maximal strip plus four maximal rows fits; a fifth does not.
	strip := pair_of(b, 2048, 256)
	testing.expect(t, accepted(Spec{images = strip, sections = []Section{{rows[:4]}}}), "strip and four rows")
	testing.expect(t, !accepted(Spec{images = strip, sections = []Section{{rows[:5]}}}), "strip and five rows")

	// Across sections, shared buffers, enabled and disabled rows, inserted separators.
	for i in 0 ..< len(rows) {
		rows[i].enabled = i % 2 == 0
	}
	three := []Section{{rows[:4]}, {rows[4:8]}, {rows[8:12]}}
	testing.expect(t, accepted(Spec{sections = three}))
	four := []Section{{rows[:4]}, {rows[4:8]}, {rows[8:12]}, {rows[12:13]}}
	testing.expect(t, !accepted(Spec{sections = four}), "a late section pushes it over")
	testing.expect(t, !accepted(Spec{icon = legacy, sections = []Section{{rows[:6]}, {rows[6:13]}}}))
	testing.expect(t, accepted(Spec{icon = legacy, sections = []Section{{rows[:6]}, {rows[6:12]}}}))
	testing.expect(t, !accepted(Spec{images = strip, sections = []Section{{rows[:2]}, {rows[2:5]}}}), "late row across a join")
	testing.expect(t, accepted(Spec{images = strip, sections = []Section{{rows[:2]}, {rows[2:4]}}}))
	// Legacy alone and the largest strip alone are far below the budget.
	testing.expect(t, accepted(Spec{icon = legacy}))
	testing.expect(t, accepted(Spec{images = strip}))

	// debit never goes negative and a failed debit leaves the allowance alone.
	left := u64(10)
	testing.expect(t, !debit(&left, 11))
	testing.expect_value(t, left, u64(10))
	testing.expect(t, debit(&left, 10))
	testing.expect_value(t, left, u64(0))
	testing.expect(t, debit(&left, 0))
	testing.expect(t, !debit(&left, 1))
}

@(test)
required_fixture :: proc(t: ^testing.T) {
	b := new_backing()
	defer delete(b)
	strip := pair_of(b, 1533, 18)
	cost, present, ok := pair_cost(strip, MAX_STRIP_W, MAX_STRIP_H)
	testing.expect(t, present && ok)
	testing.expect_value(t, cost, u64(551880))
	rows := make([]Row, 9)
	defer delete(rows)
	for i in 0 ..< 9 {
		rows[i] = Row{kind = .Action, id = u64(i + 1), title = "Warning", images = pair_of(b, 110, 18, true)}
	}
	row_cost, _, _ := pair_cost(rows[0].images, MAX_DIM, MAX_DIM)
	testing.expect_value(t, row_cost, u64(39600))
	tip := make([]u8, 15950)
	defer delete(tip)
	for i := 0; i < len(tip); i += 2 {
		tip[i], tip[i + 1] = 0xC3, 0xA9
	}
	spec := Spec{tooltip = string(tip), images = strip, sections = []Section{{rows}}}
	p := new(Plan)
	defer free(p)
	testing.expect(t, validate_spec(spec, p))
	testing.expect_value(t, p.n, 9)
	testing.expect_value(t, 551880 + 9 * 39600, 908280)
}

// ---- publication ---------------------------------------------------------------------------

@(test)
media_publication :: proc(t: ^testing.T) {
	b := new_backing()
	defer delete(b)
	r: Registry
	img := pair_of(b, 2, 2)
	good := []Row{Row{kind = .Action, id = 1, title = "a", enabled = true, images = img}, Row{kind = .Action, id = 2, title = "b", images = img}}
	secs := []Section{{good}}
	c: Candidate
	testing.expect_value(t, prepare_attach(&r, Spec{images = pair_of(b, 4, 3), sections = secs}, &c), Result.Ok)
	h, committed := commit(&r, &c)
	testing.expect(t, committed)
	testing.expect_value(t, c.plan.n, 0) // consumed: no borrowed data survives commit
	testing.expect(t, pair_absent(c.plan.rows[0].images))
	s := &r.slots[0]
	testing.expect_value(t, s.nroutes, 2)
	testing.expect(t, s.routes[0].enabled && !s.routes[1].enabled)
	tok := Token{h.slot, h.lifetime, 1}
	testing.expect_value(t, send(&r, tok, true, 0), Send_Outcome.Accepted)
	testing.expect_value(t, send(&r, tok, true, 1), Send_Outcome.Disabled)
	for _ in 1 ..< MAX_EVENTS {
		_ = send(&r, tok, true, 0)
	}
	testing.expect_value(t, send(&r, tok, true, 0), Send_Outcome.Full)
	testing.expect(t, s.overflow)
	before := r
	// Rejected media replacements preserve generations, FIFO and the sticky bit.
	bad_pair := img
	bad_pair.two.scale = 3
	late := action_rows(13, pair_of(b, 256, 256))
	defer delete(late)
	cases := [?]Spec {
		{sections = []Section{{[]Row{Row{kind = .Action, id = 1, title = "a", images = bad_pair}}}}},
		{images = Image_Pair{one = img.one}, sections = secs},
		{icon = member(b, 2, 2, 2), images = img, sections = secs},
		{tooltip = "x\x00", sections = secs},
		{sections = []Section{{late}}},
	}
	for spec, i in cases {
		testing.expectf(t, prepare_update(&r, h, spec, &c) == .Bad_Input, "case %d", i)
		testing.expect(t, !c.valid)
		testing.expect_value(t, c.plan.n, 0)
		testing.expect_value(t, r, before)
	}
	// A prepared valid replacement aborted preserves everything and discards the plan.
	testing.expect_value(t, prepare_update(&r, h, Spec{images = pair_of(b, 4, 3), sections = secs}, &c), Result.Ok)
	testing.expect_value(t, c.plan.n, 2)
	abort(&c)
	testing.expect_value(t, c.plan.n, 0)
	testing.expect(t, pair_absent(c.plan.rows[0].images))
	testing.expect_value(t, r, before)
	_, committed = commit(&r, &c)
	testing.expect(t, !committed)
	testing.expect_value(t, r, before)
	// Precedence: invalid handle, then exhaustion, then bad input.
	testing.expect_value(t, prepare_update(&r, Handle{h.slot, h.lifetime + 1}, Spec{sections = []Section{{late}}}, &c), Result.Invalid_Handle)
	r.slots[0].serial = U64_MAX
	testing.expect_value(t, prepare_update(&r, h, Spec{sections = []Section{{late}}}, &c), Result.Serial_Exhausted)
	r.slots[0].serial = 1
	// Successful replacement clears the queue and overflow, advances once.
	testing.expect_value(t, prepare_update(&r, h, Spec{sections = secs}, &c), Result.Ok)
	_, committed = commit(&r, &c)
	testing.expect(t, committed)
	testing.expect_value(t, s.revision, u64(2))
	testing.expect_value(t, s.count, 0)
	testing.expect(t, !s.overflow)
	testing.expect_value(t, send(&r, tok, true, 0), Send_Outcome.Stale)
	// Full-slot attach beats bad media.
	full: Registry
	for i in 0 ..< MAX_SLOTS {
		full.slots[i].live = true
		full.slots[i].lifetime = 1
		full.slots[i].serial = 1
	}
	testing.expect_value(t, prepare_attach(&full, Spec{sections = []Section{{late}}}, &c), Result.Capacity)
	testing.expect_value(t, prepare_attach(&r, Spec{icon = member(b, 2, 2, 2), images = img}, &c), Result.Bad_Input)
}
