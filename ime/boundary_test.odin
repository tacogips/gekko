#+test
package gekko_ime

// Boundary and differential tests. No Apple frameworks, views or events.
//
// Differential: a tiny UTF-16 oracle (documents are []u16, ranges are unit pairs, no
// byte tables) is driven by the same seeded operation stream as the production
// byte-oriented session. Both must agree on acceptance, text, selection, mark, rollback
// and on the number of notifications after every step.
//
// Boundary: NSNotFound versus unsigned maximum, wrapping lengths, interior of a
// surrogate pair, payload-relative selections, substring and rect limits, and
// UTF-16 -> UTF-8 conversion against core:unicode/utf8 over every scalar class.

import "base:runtime"
import "core:math"
import "core:testing"
import "core:unicode/utf8"
import "../text_index"

@(private = "file")
BT_MAX :: 64

@(private = "file")
Oracle :: struct {
	doc:       [BT_MAX]u16,
	n:         int,
	sl, sh:    int,
	has_mark:  bool,
	ml, mh:    int,
	has_saved: bool,
	saved:     [BT_MAX]u16,
	sn:        int,
	ssl, ssh:  int,
}

@(private = "file")
Counter :: struct {
	count: int,
}

@(private = "file")
bt_changed :: proc(user: rawptr, kind: Change_Kind, old, new: View) {
	c := (^Counter)(user)
	c.count += 1
}

@(private = "file")
bt_hooks :: proc() -> Hooks {
	return Hooks{changed = bt_changed}
}

// A unit index is a scalar start unless it is a low surrogate or out of range.
@(private = "file")
o_boundary :: proc(u: []u16, i: int) -> bool {
	if i < 0 || i > len(u) {
		return false
	}
	if i == len(u) {
		return true
	}
	return !(u[i] >= 0xDC00 && u[i] <= 0xDFFF)
}

@(private = "file")
o_range :: proc(u: []u16, r: Range) -> (lo, hi: int, ok: bool) {
	if is_missing(r) {
		return 0, 0, false
	}
	n := uint(len(u))
	if r.location > n || r.length > n - r.location {
		return 0, 0, false
	}
	lo, hi = int(r.location), int(r.location + r.length)
	return lo, hi, o_boundary(u, lo) && o_boundary(u, hi)
}

@(private = "file")
o_splice :: proc(dst: ^[BT_MAX]u16, src: []u16, a, b: int, p: []u16) -> int {
	n := 0
	for i in 0 ..< a {
		dst[n] = src[i]
		n += 1
	}
	for u in p {
		dst[n] = u
		n += 1
	}
	for i in b ..< len(src) {
		dst[n] = src[i]
		n += 1
	}
	return n
}

@(private = "file")
o_target :: proc(o: ^Oracle, repl: Range) -> (a, b: int, ok: bool) {
	if is_missing(repl) {
		if o.has_mark {
			return o.ml, o.mh, true
		}
		return o.sl, o.sh, true
	}
	return o_range(o.doc[:o.n], repl)
}

// Returns whether the oracle accepts, and applies the effect only then.
@(private = "file")
o_mark :: proc(o: ^Oracle, p: []u16, rel, repl: Range) -> bool {
	a, b, ok := o_target(o, repl)
	if !ok {
		return false
	}
	ri, rj := len(p), len(p)
	if !is_missing(rel) {
		lo, hi, rok := o_range(p, rel)
		if !rok {
			return false
		}
		ri, rj = lo, hi
	}
	prior := o^
	n := o_splice(&o.doc, prior.doc[:prior.n], a, b, p)
	o.n = n
	if len(p) == 0 {
		o.sl, o.sh = a, a
		o.has_mark, o.has_saved = false, false
		return true
	}
	o.sl, o.sh = a + ri, a + rj
	o.has_mark, o.ml, o.mh = true, a, a + len(p)
	if !prior.has_saved {
		o.has_saved = true
		o.saved = prior.doc
		o.sn, o.ssl, o.ssh = prior.n, prior.sl, prior.sh
	}
	return true
}

@(private = "file")
o_insert :: proc(o: ^Oracle, p: []u16, repl: Range) -> bool {
	a, b, ok := o_target(o, repl)
	if !ok {
		return false
	}
	prior := o^
	o.n = o_splice(&o.doc, prior.doc[:prior.n], a, b, p)
	o.sl, o.sh = a + len(p), a + len(p)
	o.has_mark, o.has_saved = false, false
	return true
}

// Returns whether the operation was effective (emits a notification).
@(private = "file")
o_unmark :: proc(o: ^Oracle) -> bool {
	if !o.has_mark {
		return false
	}
	o.has_mark, o.has_saved = false, false
	return true
}

@(private = "file")
o_cancel :: proc(o: ^Oracle) -> bool {
	if !o.has_mark {
		return false
	}
	o.doc = o.saved
	o.n = o.sn
	o.sl, o.sh = o.ssl, o.ssh
	o.has_mark, o.has_saved = false, false
	return true
}

@(private = "file")
units_of :: proc(s: string) -> []u16 {
	u, err := utf8_to_utf16(s, context.temp_allocator)
	assert(err == .None)
	return u
}

// Compares the production session against the oracle; returns false on mismatch.
@(private = "file")
agree :: proc(t: ^testing.T, s: ^Session, o: ^Oracle, c: ^Counter, expected_count: int, step: int) -> bool {
	good := true
	check :: proc(t: ^testing.T, good: ^bool, cond: bool, step: int, what: string) {
		if !cond {
			good^ = false
			testing.expectf(t, false, "step %d: %s", step, what)
		}
	}
	v := session_read(s)
	got, gerr := utf8_to_utf16(v.text, context.temp_allocator)
	check(t, &good, gerr == .None, step, "session text is valid")
	ok_text := len(got) == o.n
	if ok_text {
		for i in 0 ..< o.n {
			if got[i] != o.doc[i] {
				ok_text = false
			}
		}
	}
	check(t, &good, ok_text, step, "document text")
	sel := selected_range(s)
	check(t, &good, sel == Range{uint(o.sl), uint(o.sh - o.sl)}, step, "selection")
	check(t, &good, has_marked_text(s) == o.has_mark, step, "mark presence")
	if o.has_mark {
		check(t, &good, marked_range(s) == Range{uint(o.ml), uint(o.mh - o.ml)}, step, "mark range")
	} else {
		check(t, &good, marked_range(s) == MISSING, step, "mark missing")
	}
	sv, has_saved := session_saved(s)
	check(t, &good, has_saved == o.has_saved, step, "rollback presence")
	if has_saved && o.has_saved {
		su := units_of(sv.text)
		same := len(su) == o.sn
		if same {
			for i in 0 ..< o.sn {
				if su[i] != o.saved[i] {
					same = false
				}
			}
		}
		check(t, &good, same, step, "rollback text")
		sel_ok := sv.sel_lo >= 0 && sv.sel_lo <= sv.sel_hi && sv.sel_hi <= len(sv.text)
		if sel_ok {
			check(t, &good, len(units_of(sv.text[:sv.sel_lo])) == o.ssl, step, "rollback selection start")
			check(t, &good, len(units_of(sv.text[:sv.sel_hi])) == o.ssh, step, "rollback selection end")
		} else {
			check(t, &good, false, step, "rollback selection in bounds")
		}
	}
	check(t, &good, c.count == expected_count, step, "notification count")
	return good
}

@(private = "file")
PAYLOADS := [?]string{"", "a", "に", "にほん", "日本", "😀", "é", "a😀", "😀😀", "x\x00y", "�"}

@(private = "file")
rnd :: proc(state: ^u64, n: int) -> int {
	state^ = state^ * 6364136223846793005 + 1442695040888963407
	return int((state^ >> 33) % u64(n))
}

@(private = "file")
pick_range :: proc(state: ^u64, limit: int) -> Range {
	// Mostly valid, with deliberate out-of-bounds, wrapping and missing choices.
	switch rnd(state, 10) {
	case 0, 1, 2:
		return MISSING
	case 3:
		return Range{uint(limit + 1 + rnd(state, 3)), 0}
	case 4:
		return Range{uint(rnd(state, limit + 1)), max(uint)}
	case 5:
		return Range{max(uint), uint(rnd(state, 3))}
	case 6:
		return Range{NOT_FOUND, uint(rnd(state, 5))} // length ignored for the sentinel
	}
	loc := rnd(state, limit + 1)
	length := rnd(state, limit - loc + 1)
	return Range{uint(loc), uint(length)}
}

@(test)
test_differential_against_utf16_oracle :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	seeds := [?]u64{1, 2, 3, 20260101, 0xDEADBEEF, 12345, 987654321, 42}
	for seed in seeds {
		counter: Counter
		s: Session
		if err := session_init(&s, "a😀b", 1, 5, bt_hooks(), &counter); err != .None {
			testing.expect_value(t, err, Error.None)
			return
		}
		o: Oracle
		init_units := units_of("a😀b")
		copy(o.doc[:], init_units)
		o.n = len(init_units)
		o.sl, o.sh = 1, 3
		expected := 0
		state := seed
		failed := false
		for step in 0 ..< 400 {
			if failed {
				break
			}
			switch rnd(&state, 6) {
			case 0, 1:
				pstr := PAYLOADS[rnd(&state, len(PAYLOADS))]
				p := units_of(pstr)
				rel := pick_range(&state, len(p))
				repl := pick_range(&state, o.n)
				// The oracle must not apply a mutation the session refuses (and vice
				// versa), so run it on a copy first and compare acceptance.
				if o.n + len(p) > BT_MAX - 1 {
					break // keep documents inside the oracle's fixed buffers
				}
				trial := o
				oracle_ok := o_mark(&trial, p, rel, repl)
				err := mark_text(&s, pstr, rel, repl)
				testing.expectf(t, (err == .None) == oracle_ok, "step %d: mark acceptance err=%v oracle=%v", step, err, oracle_ok)
				if oracle_ok {
					o = trial
					expected += 1
				}
			case 2, 3:
				pstr := PAYLOADS[rnd(&state, len(PAYLOADS))]
				p := units_of(pstr)
				repl := pick_range(&state, o.n)
				if o.n + len(p) > BT_MAX - 1 {
					break
				}
				trial := o
				oracle_ok := o_insert(&trial, p, repl)
				err := insert_text(&s, pstr, repl)
				testing.expectf(t, (err == .None) == oracle_ok, "step %d: insert acceptance err=%v oracle=%v", step, err, oracle_ok)
				if oracle_ok {
					o = trial
					expected += 1
				}
			case 4:
				if o_unmark(&o) {
					expected += 1
				}
				testing.expect_value(t, unmark(&s), Error.None)
			case 5:
				if o_cancel(&o) {
					expected += 1
				}
				testing.expect_value(t, cancel(&s), Error.None)
			}
			if !agree(t, &s, &o, &counter, expected, step) {
				failed = true
			}
		}
		testing.expect_value(t, session_destroy(&s), Error.None)
	}
}

// ---------------------------------------------------------------------------------
// Boundary tests

@(private = "file")
snapshot_of :: proc(s: ^Session, c: ^Counter) -> (doc: string, lo, hi: int, mark: bool, count: int) {
	v := session_read(s)
	return v.text, v.sel_lo, v.sel_hi, v.has_mark, c.count
}

@(test)
test_not_found_versus_unsigned_maximum :: proc(t: ^testing.T) {
	c: Counter
	s: Session
	testing.expect_value(t, session_init(&s, "a😀b", 1, 5, bt_hooks(), &c), Error.None)
	defer session_destroy(&s)

	// NSNotFound is the signed maximum; any length is ignored and it means "missing".
	testing.expect_value(t, mark_text(&s, "に", MISSING, Range{NOT_FOUND, 7}), Error.None)
	testing.expect_value(t, c.count, 1)
	testing.expect_value(t, session_read(&s).text, "aにb")
	testing.expect_value(t, unmark(&s), Error.None)

	// The unsigned maximum is an ordinary out-of-bounds location. State and count stay.
	doc, lo, hi, mark, n := snapshot_of(&s, &c)
	testing.expect_value(t, mark_text(&s, "x", MISSING, Range{max(uint), 0}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "x", Range{max(uint), 0}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "x", Range{NOT_FOUND + 1, 0}), Error.Invalid_Range)
	doc2, lo2, hi2, mark2, n2 := snapshot_of(&s, &c)
	testing.expect_value(t, doc2, doc)
	testing.expect_value(t, lo2, lo)
	testing.expect_value(t, hi2, hi)
	testing.expect_value(t, mark2, mark)
	testing.expect_value(t, n2, n)

	// Queries with the sentinel fail rather than clamp.
	_, _, ok := substring(&s, MISSING)
	testing.expect(t, !ok)
	_, _, ok = first_rect(&s, MISSING)
	testing.expect(t, !ok)
}

@(test)
test_range_limits_and_wrapping :: proc(t: ^testing.T) {
	c: Counter
	s: Session
	// "a😀b" is 4 UTF-16 units.
	testing.expect_value(t, session_init(&s, "a😀b", 1, 5, bt_hooks(), &c), Error.None)
	defer session_destroy(&s)

	// location == U with length 0 is a valid end caret; any length there is not.
	testing.expect_value(t, insert_text(&s, "!", Range{4, 0}), Error.None)
	testing.expect_value(t, session_read(&s).text, "a😀b!")
	testing.expect_value(t, insert_text(&s, "!", Range{5, 1}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "!", Range{6, 0}), Error.Invalid_Range)
	// Lengths that would wrap if added to the location.
	testing.expect_value(t, insert_text(&s, "!", Range{1, max(uint)}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "!", Range{1, max(uint) - 1}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "!", Range{2, max(uint) - 1}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "!", Range{0, 6}), Error.Invalid_Range)
	// Exactly the whole document works.
	testing.expect_value(t, insert_text(&s, "z", Range{0, 5}), Error.None)
	testing.expect_value(t, session_read(&s).text, "z")
	// Empty document: only {0,0} resolves.
	testing.expect_value(t, insert_text(&s, "", Range{0, 1}), Error.None)
	testing.expect_value(t, session_read(&s).text, "")
	testing.expect_value(t, insert_text(&s, "", Range{0, 1}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "", Range{1, 0}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "", Range{0, 0}), Error.None)
}

@(test)
test_surrogate_interior_is_rejected_everywhere :: proc(t: ^testing.T) {
	c: Counter
	s: Session
	testing.expect_value(t, session_init(&s, "a😀b", 1, 5, bt_hooks(), &c), Error.None)
	defer session_destroy(&s)
	before := c.count
	// Unit 2 is inside the emoji, as a start and as an end.
	testing.expect_value(t, insert_text(&s, "x", Range{2, 0}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "x", Range{2, 1}), Error.Invalid_Range)
	testing.expect_value(t, insert_text(&s, "x", Range{1, 1}), Error.Invalid_Range)
	testing.expect_value(t, mark_text(&s, "x", MISSING, Range{0, 2}), Error.Invalid_Range)
	testing.expect_value(t, c.count, before)
	for request in ([2]Range{{2, 1}, {1, 1}}) {
		value, actual, ok := substring(&s, request)
		testing.expect(t, ok && value == "😀" && actual == Range{1, 2})
	}
	ok: bool
	_, _, ok = first_rect(&s, Range{2, 0})
	testing.expect(t, !ok)

	// Relative selection may not split a payload pair either.
	testing.expect_value(t, mark_text(&s, "😀", Range{1, 0}, MISSING), Error.Invalid_Range)
	testing.expect_value(t, mark_text(&s, "😀", Range{0, 1}, MISSING), Error.Invalid_Range)
	testing.expect_value(t, mark_text(&s, "😀", Range{0, 2}, MISSING), Error.None)
	testing.expect_value(t, selected_range(&s), Range{1, 2})
}

@(test)
test_substring_limits :: proc(t: ^testing.T) {
	c: Counter
	s: Session
	testing.expect_value(t, session_init(&s, "a😀b", 1, 5, bt_hooks(), &c), Error.None)
	defer session_destroy(&s)

	str, actual, ok := substring(&s, Range{0, 1})
	testing.expect(t, ok)
	testing.expect_value(t, str, "a")
	testing.expect_value(t, actual, Range{0, 1})
	str, _, ok = substring(&s, Range{1, 2})
	testing.expect(t, ok)
	testing.expect_value(t, str, "😀")
	str, _, ok = substring(&s, Range{0, 4})
	testing.expect(t, ok)
	testing.expect_value(t, str, "a😀b")
	str, _, ok = substring(&s, Range{3, 1})
	testing.expect(t, ok)
	testing.expect_value(t, str, "b")
	str, actual, ok = substring(&s, Range{0, 5})
	testing.expect(t, ok && str == "a😀b" && actual == Range{0, 4})
	str, actual, ok = substring(&s, Range{1, max(uint)})
	testing.expect(t, ok && str == "😀b" && actual == Range{1, 3})
	// Empty spans and starts at or past the end fail.
	for r in ([?]Range{{0, 0}, {4, 0}, {4, 1}, {5, 0}, {max(uint), 0}, MISSING}) {
		_, a2, ok2 := substring(&s, r)
		testing.expectf(t, !ok2, "range %v must fail", r)
		testing.expect_value(t, a2, MISSING)
	}
}

@(test)
test_first_rect_limits :: proc(t: ^testing.T) {
	s: Session
	rect := Rect{10, 20, 5, 12}
	actual_hi := 5
	ok_flag := true
	Geo :: struct {
		rect:      ^Rect,
		actual_hi: ^int,
		ok:        ^bool,
	}
	geo := Geo{&rect, &actual_hi, &ok_flag}
	caret :: proc(user: rawptr, v: View, lo, hi: int) -> (Rect, int, bool) {
		g := (^Geo)(user)
		return g.rect^, g.actual_hi^, g.ok^
	}
	testing.expect_value(t, session_init(&s, "a😀b", 1, 5, Hooks{caret = caret}, &geo), Error.None)
	defer session_destroy(&s)

	r, a, ok := first_rect(&s, Range{1, 2})
	testing.expect(t, ok)
	testing.expect_value(t, r, Rect{10, 20, 5, 12})
	testing.expect_value(t, a, Range{1, 2})

	// Aligned prefix of the request: the first scalar only (a prefix ending at byte 5 is
	// the whole emoji, so use "a😀b" [0,4) -> prefix [0,1)).
	actual_hi = 1
	r, a, ok = first_rect(&s, Range{0, 4})
	testing.expect(t, ok)
	testing.expect_value(t, a, Range{0, 1})

	// Failures: empty prefix of a nonempty request, past the request, splitting a pair,
	// hook failure, and invalid geometry.
	actual_hi = 0
	_, a, ok = first_rect(&s, Range{0, 4})
	testing.expect(t, !ok)
	testing.expect_value(t, a, MISSING)
	actual_hi = 7 // past the end of the request
	_, _, ok = first_rect(&s, Range{0, 4})
	testing.expect(t, !ok)
	actual_hi = 3 // interior of the emoji
	_, _, ok = first_rect(&s, Range{0, 4})
	testing.expect(t, !ok)
	actual_hi = 5
	ok_flag = false
	_, _, ok = first_rect(&s, Range{1, 2})
	testing.expect(t, !ok)
	ok_flag = true
	inf := math.inf_f64(1)
	nan := math.nan_f64()
	bad := [?]Rect{{inf, 0, 1, 1}, {0, nan, 1, 1}, {0, 0, -1, 1}, {0, 0, 1, -0.5}, {0, 0, inf, 1}, {0, 0, 1, nan}}
	for b in bad {
		rect = b
		_, _, ok = first_rect(&s, Range{1, 2})
		testing.expectf(t, !ok, "rect %v must fail", b)
	}
	rect = Rect{0, 0, 0, 0} // zero-size is valid
	// A caret (empty request) accepts an equal empty prefix.
	actual_hi = 1
	_, a, ok = first_rect(&s, Range{1, 0})
	testing.expect(t, ok)
	testing.expect_value(t, a, Range{1, 0})
	// Guard must be released after every hook call.
	testing.expect_value(t, s.busy, 0)
}

@(test)
test_hit_limits :: proc(t: ^testing.T) {
	Hit :: struct {
		off: int,
		ok:  bool,
	}
	h := Hit{5, true}
	hit :: proc(user: rawptr, v: View, p: Point) -> (int, bool) {
		x := (^Hit)(user)
		return x.off, x.ok
	}
	s: Session
	testing.expect_value(t, session_init(&s, "a😀b", 1, 5, Hooks{hit = hit}, &h), Error.None)
	defer session_destroy(&s)

	testing.expect_value(t, index_for_point(&s, Point{1, 1}), uint(3))
	h.off = 0
	testing.expect_value(t, index_for_point(&s, Point{1, 1}), uint(0))
	h.off = 6 // end of the document in bytes
	testing.expect_value(t, index_for_point(&s, Point{1, 1}), uint(4))
	for off in ([?]int{-1, 3, 7, 100}) { // negative, emoji interior, past end
		h.off = off
		testing.expectf(t, index_for_point(&s, Point{1, 1}) == NOT_FOUND, "offset %d must fail", off)
	}
	h.off = 1
	inf := math.inf_f64(1)
	testing.expect_value(t, index_for_point(&s, Point{math.nan_f64(), 0}), NOT_FOUND)
	testing.expect_value(t, index_for_point(&s, Point{inf, 0}), NOT_FOUND)
	testing.expect_value(t, index_for_point(&s, Point{0, -inf}), NOT_FOUND)
	h.ok = false
	testing.expect_value(t, index_for_point(&s, Point{0, 0}), NOT_FOUND)
	testing.expect_value(t, s.busy, 0)
}

@(test)
test_initial_selection_boundaries :: proc(t: ^testing.T) {
	c: Counter
	s: Session
	// Selection endpoints must be scalar starts and ordered; text must be valid.
	testing.expect_value(t, session_init(&s, "a😀b", 2, 5, bt_hooks(), &c), Error.Invalid_Range)
	testing.expect_value(t, session_init(&s, "a😀b", 1, 3, bt_hooks(), &c), Error.Invalid_Range)
	testing.expect_value(t, session_init(&s, "a😀b", 5, 1, bt_hooks(), &c), Error.Invalid_Range)
	testing.expect_value(t, session_init(&s, "a😀b", -1, 0, bt_hooks(), &c), Error.Invalid_Range)
	testing.expect_value(t, session_init(&s, "a😀b", 0, 7, bt_hooks(), &c), Error.Invalid_Range)
	testing.expect_value(t, session_init(&s, "a\nb", 0, 0, bt_hooks(), &c), Error.Hard_Break)
	testing.expect_value(t, session_init(&s, "a\xffb", 0, 0, bt_hooks(), &c), Error.Invalid_UTF8)
	testing.expect(t, !s.inited)
	// Boundaries at both ends are accepted.
	testing.expect_value(t, session_init(&s, "a😀b", 0, 6, bt_hooks(), &c), Error.None)
	testing.expect_value(t, selected_range(&s), Range{0, 4})
	testing.expect_value(t, session_init(&s, "x", 0, 0, bt_hooks(), &c), Error.Bound)
	testing.expect_value(t, session_destroy(&s), Error.None)
	testing.expect_value(t, session_destroy(&s), Error.None)
}

@(test)
test_utf16_conversion_boundaries :: proc(t: ^testing.T) {
	alloc := context.allocator
	// Lone and misordered surrogates are rejected, in each position.
	bad := [?][]u16 {
		{0xD800},
		{0xDC00},
		{0x61, 0xD83D},
		{0xD83D, 0x61},
		{0xDE00, 0xD83D},
		{0xD83D, 0xD83D, 0xDE00},
		{0xD83D, 0xDE00, 0xDE00},
		{0xDFFF},
	}
	for u in bad {
		out, err := utf16_to_utf8(u, alloc)
		testing.expectf(t, err == .Invalid_UTF8 && out == nil, "units %v must be rejected", u)
	}
	// NUL, U+FFFD and noncharacters survive.
	ok := [?]u16{0x61, 0, 0xFFFD, 0xFFFF, 0xD83D, 0xDE00, 0x0301}
	out, err := utf16_to_utf8(ok[:], alloc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, string(out), "a\x00\xef\xbf\xbd\xef\xbf\xbf😀\xcc\x81")
	delete(out, alloc)
	// Empty input.
	out, err = utf16_to_utf8(nil, alloc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(out), 0)
	delete(out, alloc)

	// Length bound is checked before any scan or allocation.
	big := make([]u16, text_index.MAX_TEXT_BYTES + 1, alloc)
	defer delete(big, alloc)
	_, err = utf16_to_utf8(big, alloc)
	testing.expect_value(t, err, Error.Too_Large)
	// Exactly at the cap succeeds for ASCII; one supplementary scalar crossing it fails.
	_, lerr := utf8_len_of_utf16(big[:text_index.MAX_TEXT_BYTES])
	testing.expect_value(t, lerr, Error.None)
	big[text_index.MAX_TEXT_BYTES - 2] = 0xD83D
	big[text_index.MAX_TEXT_BYTES - 1] = 0xDE00 // 4 bytes for 2 units: total cap + 2
	_, lerr = utf8_len_of_utf16(big[:text_index.MAX_TEXT_BYTES])
	testing.expect_value(t, lerr, Error.Too_Large)
}

// Differential: every scalar class against core:unicode/utf8's encoder, and the
// utf8_to_utf16 oracle against hand-split surrogates.
@(test)
test_utf16_conversion_matches_core_encoder :: proc(t: ^testing.T) {
	alloc := context.allocator
	check_cp :: proc(t: ^testing.T, cp: rune, alloc: runtime.Allocator) -> bool {
		units: [2]u16
		count := 1
		if cp >= 0x10000 {
			v := u32(cp) - 0x10000
			units[0] = u16(0xD800 + (v >> 10))
			units[1] = u16(0xDC00 + (v & 0x3FF))
			count = 2
		} else {
			units[0] = u16(cp)
		}
		out, err := utf16_to_utf8(units[:count], alloc)
		defer delete(out, alloc)
		enc, n := utf8.encode_rune(cp)
		if err != .None || len(out) != n {
			testing.expectf(t, false, "U+%X: err=%v len=%d want %d", cp, err, len(out), n)
			return false
		}
		for i in 0 ..< n {
			if out[i] != enc[i] {
				testing.expectf(t, false, "U+%X: byte %d differs", cp, i)
				return false
			}
		}
		// Inverse direction through the validated oracle (skip NUL-free restriction: none).
		back, berr := utf8_to_utf16(string(out), alloc)
		defer delete(back, alloc)
		if berr != .None || len(back) != count || back[0] != units[0] || (count == 2 && back[1] != units[1]) {
			testing.expectf(t, false, "U+%X: round trip failed (%v)", cp, berr)
			return false
		}
		return true
	}
	for cp in 0 ..< rune(0xD800) {
		if cp == '\n' || cp == '\r' || cp == 0x0B || cp == 0x0C || cp == 0x85 || cp == 0x2028 || cp == 0x2029 {
			continue // hard breaks are rejected by the validated oracle direction
		}
		if !check_cp(t, cp, alloc) {
			return
		}
	}
	for cp in rune(0xE000) ..< rune(0x10000) {
		if !check_cp(t, cp, alloc) {
			return
		}
	}
	for cp := rune(0x10000); cp <= 0x10FFFF; cp += 251 {
		if !check_cp(t, cp, alloc) {
			return
		}
	}
	for cp in ([?]rune{0x10000, 0x10FFFF, 0x1F600, 0xFFFF, 0xE000, 0xD7FF, 0x7F, 0x80, 0x7FF, 0x800}) {
		if !check_cp(t, cp, alloc) {
			return
		}
	}
}
