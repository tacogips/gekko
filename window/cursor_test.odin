#+test
package window

import "core:math"
import "core:testing"

@(test)
cursor_resolve_table :: proc(t: ^testing.T) {
	w := Window{phase = .Live, callbacks = true}
	regions := [?]Cursor_Region{{1, 2, 8, 6, .Text}, {3, 4, 2, 2, .Pointing_Hand}}
	testing.expect(t, set_cursor_regions(&w, regions[:]))
	regions[0].shape = .Resize_Horizontal // the window already has its own copy
	cases := [?]struct {x, y: f64, inside: bool, request: Maybe(Cursor), want: Cursor}{
		{1, 2, true,  nil,          .Text},
		{9, 2, true,  nil,          .Arrow},
		{1, 8, true,  nil,          .Arrow},
		{3, 4, true,  nil,          .Pointing_Hand},
		{5, 4, true,  nil,          .Text},
		{3, 6, true,  nil,          .Text},
		{3, 4, true,  .Closed_Hand, .Closed_Hand},
		{3, 4, true,  .Arrow,       .Arrow},
		{3, 4, false, .Closed_Hand, .Arrow},
	}
	for c in cases {
		window_deliver_pointer(&w, {kind = .Enter if c.inside else .Leave, x = c.x, y = c.y})
		testing.expect(t, set_cursor(&w, c.request))
		testing.expectf(t, current_cursor(&w) == c.want, "cursor decision at (%g, %g): wanted %v, got %v",
			c.x, c.y, c.want, current_cursor(&w))
	}
}

@(test)
cursor_sequences :: proc(t: ^testing.T) {
	alphabet := [6]Pointer{
		{kind = .Enter, x = 6, y = 6}, {kind = .Leave, x = 6, y = 6},
		{kind = .Move, x = 6, y = 6},  {kind = .Move, x = 10, y = 6},
		{kind = .Drag, x = 11, y = 6}, {kind = .Up, x = 11, y = 6},
	}
	for sequence in 0 ..< 6*6*6*6*6 {
		w := Window{phase = .Live, callbacks = true, metrics_valid = true,
		            metrics = {width = 10, height = 10}}
		set_cursor(&w, .Text)
		inside := false
		remaining := sequence
		for step in 0 ..< 5 {
			action := remaining % len(alphabet)
			remaining /= len(alphabet)
			// Independent oracle: each action either fixes inside or preserves it.
			next := [6]bool{true, false, true, false, inside, false}
			inside = next[action]
			window_deliver_pointer(&w, alphabet[action])
			want: Cursor = .Text if inside else .Arrow
			if !testing.expectf(t, current_cursor(&w) == want, "sequence %d step %d: wanted %v", sequence, step, want) {
				return
			}
		}
	}
}

@(test)
cursor_is_restored :: proc(t: ^testing.T) {
	for end in ([?]enum {Leave, Stop, Failure, Hidden, Unused}{.Leave, .Stop, .Failure, .Hidden, .Unused}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		// lifetime: the fixture keeps the fake backend alive for the window's entire life.
		w := Window{phase = .Live, callbacks = true, ctx = context, b = &f.b}
		window_deliver_pointer(&w, {kind = .Enter, x = 2, y = 3})
		if end != .Unused {
			testing.expect(t, set_cursor_regions(&w, []Cursor_Region{{0, 0, 8, 8, .Text}}))
			window_deliver_pointer(&w, {kind = .Move, x = 2, y = 3})
		}
		switch end {
		case .Leave:   window_deliver_pointer(&w, {kind = .Leave, x = 2, y = 3})
		case .Stop:    request_close(&w)
		case .Failure: window_fail(&w, .Gpu, "fixture")
		case .Hidden:
			f.visibility = .Covered
			window_cursor_poll(&w)
			testing.expect_value(t, f.cursor_count, 1)
			f.visibility = .Hidden
		case .Unused:
		}
		window_cursor_poll(&w)
		want_count := 0 if end == .Unused else 2
		testing.expectf(t, f.cursor_count == want_count && current_cursor(&w) == .Arrow,
			"cursor must restore the arrow on %v", end)
		if end != .Unused {
			testing.expect_value(t, [2]Cursor{f.cursor_shapes[0], f.cursor_shapes[1]}, [2]Cursor{.Text, .Arrow})
		}
		if end == .Hidden {
			window_deliver_pointer(&w, {kind = .Move, x = 2, y = 3})
			testing.expect_value(t, current_cursor(&w), Cursor.Text)
			testing.expect_value(t, f.cursor_count, 3)
		}
	}
}

@(test)
cursor_refuses_bad_input :: proc(t: ^testing.T) {
	w := Window{phase = .Live, callbacks = true}
	window_deliver_pointer(&w, {kind = .Move, x = 1, y = 1}) // no metrics yet
	testing.expect(t, set_cursor_regions(&w, []Cursor_Region{{0, 0, 4, 4, .Text}}))
	bad := [?]Cursor_Region{
		{math.nan_f64(), 0, 4, 4, .Arrow},
		{0, 0, math.inf_f64(1), 4, .Arrow},
		{0, 0, 4, 0, .Arrow},
		{0, 0, -4, 4, .Arrow},
		{1.7e308, 0, 1.7e308, 4, .Arrow},
	}
	for r in bad {
		testing.expect(t, !set_cursor_regions(&w, []Cursor_Region{{0, 0, 4, 4, .Arrow}, r}))
		testing.expect_value(t, current_cursor(&w), Cursor.Text)
	}
	too_many: [MAX_CURSOR_REGIONS + 1]Cursor_Region
	for &r in too_many {r = {0, 0, 4, 4, .Arrow}}
	testing.expect(t, !set_cursor_regions(&w, too_many[:]))
	testing.expect_value(t, current_cursor(&w), Cursor.Text)
	testing.expect(t, !set_cursor_regions(nil, nil) && !set_cursor(nil, .Arrow))
	w.stopped = true
	testing.expect(t, !set_cursor_regions(&w, nil) && !set_cursor(&w, .Arrow))
	testing.expect_value(t, current_cursor(&w), Cursor.Text)
}

@(test)
cursor_unattended_decides_only :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	testing.expect(t, unattended_backend.cursor == nil)
	f.b.cursor = nil
	// lifetime: f owns the fake backend while the fixture is live.
	w := Window{config = {unattended = true}, phase = .Live, callbacks = true, b = &f.b}
	testing.expect(t, set_cursor_regions(&w, []Cursor_Region{{0, 0, 16, 16, .Text}}))
	testing.expect(t, !window_deliver_button(&w, {.Secondary, {kind = .Down, x = 8, y = 8}}))
	testing.expect_value(t, current_cursor(&w), Cursor.Text)
	testing.expect_value(t, f.cursor_count, 0)
	testing.expect_value(t, w.cursor.native, Cursor.Arrow)
}
