#+test
package window

import "core:testing"
import gm "../metal"

@(private = "file")
Mo :: struct {heard: [8]bool, n: int, in_init: bool, agree, nest, stop: bool}
@(private = "file")
mo_hooks :: proc() -> Hooks {
	return Hooks{
		init = proc(w: ^Window, user: rawptr, native: Native, r: ^gm.Renderer) -> bool {
			(^Mo)(user).in_init = reduced_motion(w)
			return true
		},
		close = proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {},
		draw = proc(w: ^Window, user: rawptr, f: Frame) -> bool {return true},
		key = proc(w: ^Window, user: rawptr, k: Key) -> bool {window_motion_poll(w); return true},
		reduce_motion = proc(w: ^Window, user: rawptr, reduced: bool) {
			s := (^Mo)(user)
			s.heard[s.n] = reduced
			s.n += 1
			s.agree = reduced_motion(w) == reduced
			if s.nest {window_motion_poll(w)}
			if s.stop {request_close(w)}
		},
	}
}

@(test)
motion_setting :: proc(t: ^testing.T) {
	testing.expect(t, reduced_motion(nil))
	for start in ([2]bool{false, true}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.reduced_motion = start
		s: Mo
		w: Window
		testing.expect(t, reduced_motion(&w))
		testing.expect(t, window_begin(&w, Config{title = "t", width = 800, height = 600, backend = &f.b}, mo_hooks(), &s, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect(t, window_enter_init(&w) && s.in_init == start)
		window_motion_poll(&w)
		testing.expect_value(t, s.n, 0) // unchanged: nothing to tell
		f.reduced_motion = !start
		testing.expect(t, reduced_motion(&w) == start) // not told yet
		window_deliver_key(&w, Key{kind = .Down}) // a poll inside another hook
		testing.expect_value(t, s.n, 0)
		s.nest = true
		window_motion_poll(&w)
		window_motion_poll(&w)
		testing.expect(t, s.n == 1 && s.heard[0] == !start && s.agree)
		s.stop = true
		f.reduced_motion = start
		window_motion_poll(&w)
		f.reduced_motion = !start
		window_motion_poll(&w)
		testing.expect(t, s.n == 2 && s.heard[1] == start && w.stopped && w.depth == 0)
		window_unwind_begin(&w)
		testing.expect(t, window_cleanup(&w))
	}
}

@(test)
motion_config :: proc(t: ^testing.T) {
	Case :: struct {hook, entry, unattended: bool}
	for c in ([?]Case{{true, false, false}, {false, true, false}, {true, true, true}, {true, false, true}}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		f.reduced_motion = false
		if !c.entry {f.b.reduce_motion = nil}
		h := mo_hooks()
		if !c.hook {h.reduce_motion = nil}
		s: Mo
		w: Window
		config := Config{title = "t", width = 800, height = 600, backend = &f.b, unattended = c.unattended}
		ok := window_begin(&w, config, h, &s, &f.b)
		if c.hook && !c.entry && !c.unattended {
			testing.expect(t, !ok && w.failure == .Bad_Config)
			continue
		}
		testing.expect(t, ok)
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect(t, window_enter_init(&w))
		testing.expect_value(t, reduced_motion(&w), c.unattended)
		f.reduced_motion = true
		window_motion_poll(&w)
		testing.expect(t, reduced_motion(&w) == true)
		testing.expect_value(t, s.n, int(c.hook && !c.unattended))
		request_close(&w)
		testing.expect(t, window_unwind_begin(&w) && window_cleanup(&w))
	}
	// A change made during init is told once the window is Live.
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	Change :: struct {mo: Mo, f: ^Fake}
	s := Change{f = &f}
	w: Window
	h := mo_hooks()
	h.init = proc(w: ^Window, user: rawptr, native: Native, r: ^gm.Renderer) -> bool {
		(^Change)(user).f.reduced_motion = true
		window_motion_poll(w) // not Live yet
		return (^Change)(user).mo.n == 0 && !reduced_motion(w)
	}
	testing.expect(t, window_begin(&w, Config{title = "t", width = 800, height = 600, backend = &f.b}, h, &s, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t, window_enter_init(&w))
	window_motion_poll(&w)
	testing.expect(t, s.mo.n == 1 && s.mo.heard[0] && reduced_motion(&w))
	request_close(&w)
	testing.expect(t, window_unwind_begin(&w) && window_cleanup(&w))
}

@(test)
visibility_current :: proc(t: ^testing.T) {
	testing.expect_value(t, current_visibility(nil), Visibility.Hidden)
	for unattended in ([2]bool{false, true}) {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		s: Mo
		w: Window
		testing.expect_value(t, current_visibility(&w), Visibility.Hidden) // before begin
		config := Config{title = "t", width = 800, height = 600, backend = &f.b, unattended = unattended}
		testing.expect(t, window_begin(&w, config, mo_hooks(), &s, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect(t, window_enter_init(&w))
		for v in ([3]Visibility{.Visible, .Covered, .Hidden}) {
			f.visibility = v
			testing.expect_value(t, current_visibility(&w), Visibility.Hidden if unattended else v)
		}
		f.visibility = .Visible
		request_close(&w)
		testing.expect(t, window_unwind_begin(&w) && window_cleanup(&w))
		testing.expect_value(t, current_visibility(&w), Visibility.Hidden)
	}
}
