#+test
package window

import "core:testing"
import gm "../metal"

@(private = "file")
Ck :: struct {ticks: int, last: Frame_Tick, answer: bool, act: proc(w: ^Window), closed, bad: bool}
@(private = "file")
ck_hooks :: proc() -> Hooks {
	return Hooks{
		init = proc(w: ^Window, user: rawptr, native: Native, r: ^gm.Renderer) -> bool {return !frame_clock_start(w)},
		close = proc(w: ^Window, user: rawptr, native: Native, reason: Reason) {(^Ck)(user).closed = true},
		draw = proc(w: ^Window, user: rawptr, f: Frame) -> bool {return true},
		frame_tick = proc(w: ^Window, user: rawptr, t: Frame_Tick) -> bool {
			s := (^Ck)(user)
			s.ticks += 1
			s.last = t
			s.bad ||= s.closed || w.stopped || w.depth != 1
			if s.act != nil {s.act(w)}
			return s.answer
		},
	}
}
@(private = "file")
ck_open :: proc(w: ^Window, f: ^Fake, s: ^Ck) -> bool {
	if !window_begin(w, Config{title = "t", width = 800, height = 600, backend = &f.b}, ck_hooks(), s, &f.b) {return false}
	for w.acquired != SLOTS_ALL && window_acquire_next(w) {}
	return window_enter_init(w)
}
@(private = "file")
Ev :: enum {Start, Pause, Stop, Show, Hide, Cover, Health, Frame, Frame_End, Frame_End_Start, Frame_Stop, Frame_Pause, Frame_Close, Late, Close}

// Every sequence of four events after a start. The oracle reads the raw history only.
@(test)
clock_sequences :: proc(t: ^testing.T) {
	N :: 5
	K :: len(Ev)
	total := K * K * K * K
	heard := 0
	for code in 0 ..< total {
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		s: Ck
		w: Window
		if !testing.expect(t, ck_open(&w, &f, &s)) {return}
		ev: [N]Ev
		c := code
		for i in 1 ..< N {ev[i] = Ev(c % K); c /= K}
		took: [N]bool // the host heard a tick at event i
		now := i64(1_000_000)
		at: [N]i64
		want_time: i64
		for e, i in ev {
			now += 250_000 if e == .Health else 10_000
			at[i] = now
			// --- oracle: what must happen at a frame
			is_frame := e >= .Frame && e <= .Frame_Close
			if is_frame {
				running, seen, live := false, true, true
				run_known, seen_known := false, false
				for j := i - 1; j >= 0; j -= 1 {
					p := ev[j]
					live &&= p != .Close && !(p == .Frame_Close && took[j])
					if !seen_known && (p == .Show || p == .Hide || p == .Cover) {seen, seen_known = p == .Show, true}
					if !run_known {
						if p == .Start || p == .Frame_End_Start && took[j] {running, run_known = true, true}
						if p == .Pause || p == .Stop || (p == .Frame_End || p == .Frame_Stop || p == .Frame_Pause) && took[j] {run_known = true}
					}
				}
				took[i] = running && seen && live
				if took[i] {
					// Walk back to the previous tick; any gap in service adds no time, and a stop
					// in between restarts at zero.
					prev, broken, zero, hid := -1, false, false, false
					for j in 0 ..< i {
						p := ev[j]
						if took[j] {prev, broken, zero = j, false, false}
						#partial switch p {
						case .Hide: hid = true
						case .Show: hid = false
						case .Cover: hid, broken = true, true
						case .Pause: broken = true
						case .Stop: broken, zero = true, true
						case .Frame_End, .Frame_Stop: if took[j] {broken, zero = true, true}
						case .Frame_Pause: if took[j] {broken = true}
						}
						if hid && p != .Hide && p != .Late && p != .Pause && p != .Stop {broken = true}
					}
					if zero || prev < 0 {want_time = 0}
					if prev >= 0 && !broken {want_time += min(at[i] - at[prev], 100_000)}
				}
			}
			// --- production
			before := s.ticks
			s.answer, s.act = true, nil
			switch e {
			case .Start: frame_clock_start(&w)
			case .Pause: frame_clock_pause(&w)
			case .Stop: frame_clock_stop(&w)
			case .Show: f.visibility = .Visible; window_frame_clock_sync(&w)
			case .Hide: f.visibility = .Hidden
			case .Cover: f.visibility = .Covered; window_frame_clock_sync(&w)
			case .Health: window_frame_clock_sync(&w)
			case .Late: fake_frame(&w, &f, f.clock_id - 1, now, 10_000)
			case .Close: request_close(&w)
			case .Frame:
			case .Frame_End: s.answer = false
			case .Frame_End_Start: s.answer = false; s.act = proc(w: ^Window) {frame_clock_start(w)}
			case .Frame_Stop: s.act = proc(w: ^Window) {frame_clock_stop(w)}
			case .Frame_Pause: s.answer = false; s.act = proc(w: ^Window) {frame_clock_pause(w)}
			case .Frame_Close: s.act = proc(w: ^Window) {request_close(w)}
			}
			if is_frame {fake_frame(&w, &f, f.clock_id, now, 10_000)}
			got := s.ticks - before
			ok := got == int(took[i]) && !s.bad && w.depth == 0
			if took[i] {ok &&= s.last.time_us == want_time; heard += 1}
			// The native source exists only for a running clock of a live window.
			ok &&= f.clock_id == 0 || w.clock.phase == .Running && !w.stopped
			ok &&= f.counts[.Clock_On] - f.counts[.Clock_Off] == int(f.clock_id != 0)
			if !ok {
				testing.expectf(t, false, "events %v at %d: heard %d want %v time %d want %d", ev, i, got, took[i], s.last.time_us, want_time)
				return
			}
		}
		request_close(&w)
		if f.clock_id != 0 || fake_frame(&w, &f, f.clock_ids, now, 10_000) || !window_unwind_begin(&w) || !window_cleanup(&w) {
			testing.expectf(t, false, "events %v: alive after stop", ev)
			return
		}
	}
	testing.expect_value(t, total, 50625)
	testing.expect(t, heard > 10_000)
}

@(test)
clock_step_table :: proc(t: ^testing.T) {
	Row :: struct {now, interval, delta: i64, missed: int}
	rows := [?]Row{
		{1000, 16_667, 0, 0}, // first tick
		{17_667, 16_667, 16_667, 0},
		{51_001, 16_667, 33_334, 1},
		{51_001, 16_667, 0, 0}, // the same frame twice
		{40_000, 16_667, 0, 0}, // time goes back
		{67_668, 16_667, 16_667, 0}, // measured from 51_001, not 40_000
		{76_001, 8_333, 8_333, 0}, // a faster display
		{576_001, 8_333, 100_000, 59},
		{10_576_001, 8_333, 100_000, 120},
		{10_576_002, 0, 1, 0},
	}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	s := Ck{answer = true}
	w: Window
	testing.expect(t, ck_open(&w, &f, &s) && frame_clock_start(&w))
	sum: i64
	for r, i in rows {
		testing.expect(t, fake_frame(&w, &f, f.clock_id, r.now, r.interval))
		sum += r.delta
		testing.expectf(t, s.last.delta_us == r.delta && s.last.missed == r.missed && s.last.time_us == sum, "row %d %v", i, s.last)
	}
	request_close(&w)
	window_unwind_begin(&w)
	testing.expect(t, window_cleanup(&w))
}

@(private = "file")
ck_close :: proc(w: ^Window) -> bool {
	request_close(w)
	return window_unwind_begin(w) && window_cleanup(w)
}

@(test)
clock_refusals :: proc(t: ^testing.T) {
	testing.expect(t, !frame_clock_start(nil) && frame_clock_phase(nil) == .Stopped)
	// Without the hook.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		s: Ck
		w: Window
		h := ck_hooks()
		h.frame_tick = nil
		h.init = proc(w: ^Window, user: rawptr, native: Native, r: ^gm.Renderer) -> bool {return true}
		testing.expect(t, window_begin(&w, Config{title = "t", width = 800, height = 600, backend = &f.b}, h, &s, &f.b))
		for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
		testing.expect(t, window_enter_init(&w) && !frame_clock_start(&w) && frame_clock_phase(&w) == .Stopped)
		testing.expect(t, ck_close(&w))
	}
	// Inside init (ck_hooks fails init if that start succeeds), after stop, without a source, while hidden.
	{
		f: Fake
		fake_init(&f)
		defer fake_destroy(&f)
		s := Ck{answer = true}
		w: Window
		testing.expect(t, ck_open(&w, &f, &s))
		f.fail_clock = true
		testing.expect(t, !frame_clock_start(&w) && frame_clock_phase(&w) == .Stopped && f.clock_id == 0)
		f.fail_clock = false
		samples := f.visibility_samples
		window_frame_clock_sync(&w)
		testing.expect_value(t, f.visibility_samples, samples) // an idle clock samples nothing
		f.visibility = .Hidden
		testing.expect(t, frame_clock_start(&w) && frame_clock_phase(&w) == .Running && f.clock_id == 0)
		f.fail_clock = true // the source fails later: stays Running and retries
		f.visibility = .Visible
		testing.expect(t, !window_frame_clock_sync(&w) && frame_clock_phase(&w) == .Running && f.clock_id == 0)
		f.fail_clock = false
		testing.expect(t, window_frame_clock_sync(&w) && f.clock_id != 0)
		request_close(&w)
		testing.expect(t, !frame_clock_start(&w) && frame_clock_phase(&w) == .Stopped && f.clock_id == 0)
		testing.expect(t, window_unwind_begin(&w) && window_cleanup(&w))
	}
	// A hook without its backend entry is Bad_Config; unattended windows ignore it.
	for missing in 0 ..< 2 {
		for unattended in ([2]bool{false, true}) {
			f: Fake
			fake_init(&f)
			defer fake_destroy(&f)
			if missing == 0 {f.b.frame_clock = nil} else {f.b.visibility = nil}
			s: Ck
			w: Window
			c := Config{title = "t", width = 800, height = 600, backend = &f.b, unattended = unattended}
			ok := window_begin(&w, c, ck_hooks(), &s, &f.b)
			testing.expect(t, ok == unattended)
			if !ok {
				testing.expect_value(t, w.failure, Failure.Bad_Config)
				continue
			}
			for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
			testing.expect(t, window_enter_init(&w) && !frame_clock_start(&w) && f.clock_ids == 0)
			testing.expect(t, ck_close(&w))
		}
	}
}

@(test)
clock_nested :: proc(t: ^testing.T) {
	Nest :: struct {ck: Ck, f: ^Fake, inner: bool}
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	s := Nest{ck = {answer = true}, f = &f, inner = true}
	w: Window
	h := ck_hooks()
	h.key = proc(w: ^Window, user: rawptr, k: Key) -> bool {
		n := (^Nest)(user)
		n.inner = fake_frame(w, n.f, n.f.clock_id, 10_000, 10_000)
		return true
	}
	testing.expect(t, window_begin(&w, Config{title = "t", width = 800, height = 600, backend = &f.b}, h, &s, &f.b))
	for w.acquired != SLOTS_ALL && window_acquire_next(&w) {}
	testing.expect(t, window_enter_init(&w) && frame_clock_start(&w))
	window_deliver_key(&w, Key{kind = .Down})
	testing.expect(t, !s.inner && s.ck.ticks == 0)
	testing.expect(t, fake_frame(&w, &f, f.clock_id, 20_000, 10_000) && s.ck.ticks == 1)
	testing.expect(t, ck_close(&w))
}

@(test)
clock_reopen :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f)
	defer fake_destroy(&f)
	s := Ck{answer = true}
	w: Window
	testing.expect(t, ck_open(&w, &f, &s) && frame_clock_start(&w))
	testing.expect(t, fake_frame(&w, &f, f.clock_id, 1_000, 10_000) && fake_frame(&w, &f, f.clock_id, 11_000, 10_000))
	testing.expect_value(t, s.last.time_us, i64(10_000))
	old := f.clock_id
	testing.expect(t, ck_close(&w))
	testing.expect(t, ck_open(&w, &f, &s))
	testing.expect_value(t, frame_clock_phase(&w), Clock_Phase.Stopped)
	testing.expect(t, frame_clock_start(&w))
	before := s.ticks
	testing.expect(t, !fake_frame(&w, &f, old, 21_000, 10_000) && s.ticks == before)
	testing.expect(t, fake_frame(&w, &f, f.clock_id, 31_000, 10_000))
	testing.expect(t, s.last.time_us == 0 && s.last.delta_us == 0)
	testing.expect(t, ck_close(&w))
}
