#+test
package window

// The visibility hook on the fake backend, through the production session.

import "core:testing"
import gm "../metal"

@(private = "file")
Vis :: struct {
	heard:       [16]Visibility,
	n:           int,
	closes:      int,
	nest:        bool, // poll from inside the hook
	stop:        bool, // request_close inside the hook
	draw_polls:  bool, // poll from inside the draw hook
	draw_grew:   bool,
	fake:        ^Fake,
	lifecycle_samples: int, // samples taken by polls inside init and close
}

@(private = "file")
vis_poll_counting :: proc(w: ^Window, s: ^Vis) {
	before := s.fake.visibility_samples
	window_visibility_poll(w, true)
	s.lifecycle_samples += s.fake.visibility_samples - before
}

@(private = "file")
vis_init :: proc(w: ^Window, user: rawptr, native: Native, renderer: ^gm.Renderer) -> bool {
	vis_poll_counting(w, (^Vis)(user))
	return true
}

@(private = "file")
vis_draw :: proc(w: ^Window, user: rawptr, f: Frame) -> bool {return true}

@(private = "file")
vis_close :: proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {
	s := (^Vis)(user)
	s.closes += 1
	vis_poll_counting(w, s)
}

@(private = "file")
vis_key :: proc(w: ^Window, user: rawptr, k: Key) -> bool {
	s := (^Vis)(user)
	before := s.fake.visibility_samples
	window_visibility_poll(w, true)
	s.draw_grew = s.fake.visibility_samples != before
	return true
}

@(private = "file")
vis_hook :: proc(w: ^Window, user: rawptr, v: Visibility) {
	s := (^Vis)(user)
	if s.n < len(s.heard) {s.heard[s.n] = v}
	s.n += 1
	if s.nest {window_visibility_poll(w, true)}
	if s.stop {request_close(w)}
}

@(private = "file")
vis_hooks :: proc(hook := true) -> Hooks {
	h := Hooks{init = vis_init, draw = vis_draw, close = vis_close, key = vis_key}
	if hook {h.visibility = vis_hook}
	return h
}

@(private = "file")
vis_open :: proc(t: ^testing.T, w: ^Window, f: ^Fake, s: ^Vis, hooks: Hooks, unattended := false) -> bool {
	s.fake = f
	config := Config{title = "t", width = 800, height = 600, backend = &f.b, unattended = unattended}
	if !window_begin(w, config, hooks, s, &f.b) {return false}
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	return window_enter_init(w)
}

@(private = "file")
vis_retire :: proc(t: ^testing.T, w: ^Window) {
	request_close(w)
	window_unwind_begin(w)
	testing.expect(t, window_cleanup(w))
}

// Every sequence of five events out of six: {Visible, Covered, Hidden} x {notification, tick}.
// The oracle looks back over the raw history: Covered is told at a tick only if the current
// run of covered samples already held a tick.
@(test)
visibility_sequences :: proc(t: ^testing.T) {
	total := 1
	for _ in 0 ..< 5 {total *= 6}
	testing.expect_value(t, total, 7776)
	for code in 0 ..< total {
		s: Vis
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		w: Window
		if !vis_open(t, &w, &f, &s, vis_hooks()) {
			testing.fail(t)
			return
		}
		want: [8]Visibility
		m := 0
		last := Visibility.Visible
		events: [5][2]int // sample, tick
		c := code
		for i in 0 ..< 5 {
			events[i] = {(c % 6) / 2, c % 2}
			c /= 6
			f.visibility = Visibility(events[i][0])
			window_visibility_poll(&w, events[i][1] == 1)
			covered := int(Visibility.Covered)
			say := events[i][0] != covered
			if !say && events[i][1] == 1 {
				for j := i - 1; j >= 0 && events[j][0] == covered; j -= 1 {
					if events[j][1] == 1 {say = true}
				}
			}
			if say && Visibility(events[i][0]) != last {
				last = Visibility(events[i][0])
				want[m] = last
				m += 1
			}
		}
		same := s.n == m
		for i in 0 ..< min(m, s.n) {same &&= s.heard[i] == want[i]}
		if !same {
			testing.expectf(t, false, "events %v heard %v want %v", events, s.heard[:min(s.n, len(s.heard))], want[:m])
			return
		}
		// After stop nothing is sampled or delivered, even with a new value.
		request_close(&w)
		f.visibility = .Hidden if last != .Hidden else .Visible
		samples := f.visibility_samples
		window_visibility_poll(&w, true)
		window_visibility_poll(&w, false)
		after_stop := f.visibility_samples - samples
		window_unwind_begin(&w)
		cleaned := window_cleanup(&w)
		if after_stop != 0 || s.n != m || !cleaned || s.lifecycle_samples != 0 {
			testing.expectf(t, false, "events %v: after stop %d, lifecycle %d, heard %d", events, after_stop, s.lifecycle_samples, s.n)
			return
		}
	}
}

@(test)
visibility_nested :: proc(t: ^testing.T) {
	s: Vis
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	w: Window
	testing.expect(t, vis_open(t, &w, &f, &s, vis_hooks()))

	// Inside another hook nothing is sampled; the next tick delivers.
	f.visibility = .Hidden
	_, delivered := window_deliver_key(&w, Key{kind = .Down})
	testing.expect(t, delivered && !s.draw_grew)
	testing.expect_value(t, s.n, 0)
	window_visibility_poll(&w, true)
	testing.expect_value(t, s.n, 1)

	// A poll from inside the visibility hook takes no sample and delivers nothing.
	s.nest = true
	f.visibility = .Visible
	samples := f.visibility_samples
	window_visibility_poll(&w, true)
	testing.expect_value(t, f.visibility_samples, samples + 1)
	testing.expect_value(t, s.n, 2)

	// request_close inside the hook unwinds cleanly and nothing more is delivered.
	s.nest, s.stop = false, true
	f.visibility = .Hidden
	window_visibility_poll(&w, false)
	testing.expect_value(t, s.n, 3)
	testing.expect_value(t, w.depth, 0)
	testing.expect(t, w.stopped)
	f.visibility = .Visible
	window_visibility_poll(&w, true)
	testing.expect_value(t, s.n, 3)
	window_unwind_begin(&w)
	testing.expect(t, window_cleanup(&w))
	testing.expect_value(t, s.closes, 1)
}

@(test)
visibility_config :: proc(t: ^testing.T) {
	// A set hook with a backend that lacks the entry is refused before anything is acquired.
	{
		s: Vis
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.b.visibility = nil
		w: Window
		testing.expect(t, !vis_open(t, &w, &f, &s, vis_hooks()))
		testing.expect_value(t, w.failure, Failure.Bad_Config)
	}
	// A nil hook needs no entry and takes no sample.
	{
		s: Vis
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.b.visibility = nil
		w: Window
		testing.expect(t, vis_open(t, &w, &f, &s, vis_hooks(false)))
		f.visibility = .Hidden
		window_visibility_poll(&w, true)
		window_visibility_poll(&w, false)
		testing.expect_value(t, f.visibility_samples, 0)
		testing.expect_value(t, s.n, 0)
		vis_retire(t, &w)
	}
	// An unattended window ignores the hook and needs no entry.
	for entry in ([2]bool{true, false}) {
		s: Vis
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		if !entry {f.b.visibility = nil}
		w: Window
		testing.expectf(t, vis_open(t, &w, &f, &s, vis_hooks(), true), "unattended: %v", w.failure)
		f.visibility = .Hidden
		window_visibility_poll(&w, true)
		testing.expect_value(t, f.visibility_samples, 0)
		testing.expect_value(t, s.n, 0)
		vis_retire(t, &w)
	}
}

// A second session on the same storage starts from Visible.
@(test)
visibility_reopen :: proc(t: ^testing.T) {
	w: Window
	for round in 0 ..< 2 {
		s: Vis
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		testing.expect(t, vis_open(t, &w, &f, &s, vis_hooks()))
		f.visibility = .Visible
		window_visibility_poll(&w, true)
		testing.expectf(t, s.n == 0, "round %d: heard Visible without a change", round)
		f.visibility = .Covered
		window_visibility_poll(&w, true)
		testing.expectf(t, s.n == 0, "round %d: Covered was told after one tick", round)
		window_visibility_poll(&w, true)
		testing.expect(t, s.n == 1 && s.heard[0] == .Covered)
		f.visibility = .Hidden
		window_visibility_poll(&w, false)
		testing.expect(t, s.n == 2 && s.heard[1] == .Hidden)
		vis_retire(t, &w)
	}
}
