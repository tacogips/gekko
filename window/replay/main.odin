#+feature dynamic-literals
package main

// Test-only replay runner for window/lifecycle.qnt. Not part of the shipping package.
//
// Follows ui/replay/main.odin and vendor/raven/replay/main.odin: a q.Model with
// selector `op`. Each action drives the REAL session procedures (window_begin,
// window_acquire_next, window_enter_init, window_frame_cycle, window_cleanup, ...) on
// the fake native backend from the applied op and its integer argument alone. State is
// never restored from expected columns. Callbacks and releases are observed through
// independent counters, and `matches` compares every column on every row, including
// init and the previous-value and effect columns.
//
// Build/run: RAVEN_RUNNER=window/replay bin/raven quint test window/lifecycle.qnt safe N S SEED
// Direct:    odin build window/replay -out:"$(bin/raven home)/window_replay" && "$(bin/raven home)/window_replay" TRACE...
// Negative:  "$(bin/raven home)/window_replay" --negative   (a mutated expected column must be rejected)
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import q "../../vendor/raven/quint-odin"
import gm "../../metal"
import win ".."

// Hook state: counters plus switches the actions set before a step.
Probe :: struct {
	inits, quiet, closes, draws, pointers: int,
	reject_init:                    bool,
	close_in_init:                  bool,
	close_in_draw:                  bool,
	close_in_pointer:               bool,
	draw_fails:                     bool,
	defer_in_draw:                  bool,
	defer_ok:                       bool,
}

Sut :: struct {
	ready:   bool,
	f:       win.Fake, // stable address: the backend points at it
	w:       win.Window,
	p:       Probe,
	op:      string, // applied op (a literal owned by the model, never freed)
	arg:     i64,
	fx:      i64,
	pphase:  i64,
	psub:    i64,
	pfin:    i64,
	pfail:   i64,
	pstops:  i64,
	pwake:   i64,
	// Counters before the step, for effect extraction.
	c0:      [win.Fake_Op]int,
	p0:      Probe,
}

// ---- hooks -------------------------------------------------------------------

probe_of :: proc(user: rawptr) -> ^Probe {
	return (^Probe)(user)
}

h_init :: proc(w: ^win.Window, user: rawptr, native: win.Native, renderer: ^gm.Renderer) -> bool {
	p := probe_of(user)
	p.inits += 1
	if p.close_in_init {
		win.request_close(w)
	}
	return !p.reject_init
}

h_pointer :: proc(w: ^win.Window, user: rawptr, e: win.Pointer) {
	p := probe_of(user)
	p.pointers += 1
	if p.close_in_pointer {
		win.request_close(w)
	}
}

h_draw :: proc(w: ^win.Window, user: rawptr, f: win.Frame) -> bool {
	p := probe_of(user)
	p.draws += 1
	if p.defer_in_draw {
		p.defer_ok = win.defer_frame(w)
		return true
	}
	if p.close_in_draw {
		win.request_close(w)
	}
	return !p.draw_fails
}

h_quiesce :: proc(user: rawptr, reason: win.Reason) {
	probe_of(user).quiet += 1
}

h_close :: proc(w: ^win.Window, user: rawptr, native: win.Native, reason: win.Reason) {
	probe_of(user).closes += 1
}

hooks :: proc() -> win.Hooks {
	return win.Hooks{init = h_init, pointer = h_pointer, draw = h_draw, quiesce = h_quiesce, close = h_close}
}

// ---- plumbing ------------------------------------------------------------------

bounded :: proc(row: q.Row, lo, hi: i64) -> (i64, bool) {
	v, ok := q.integer(row["arg"])
	if !ok || v < lo || v > hi {
		fmt.eprintfln("bad argument arg (want %d..%d)", lo, hi)
		return 0, false
	}
	return v, true
}

gpu :: proc(s: ^Sut) -> (sub, fin, comp, gf: i64) {
	g := &s.w.gpu
	return i64(sync.atomic_load(&g.submitted)), i64(sync.atomic_load(&g.finished)), i64(sync.atomic_load(&g.completed)), i64(sync.atomic_load(&g.failed))
}

// Captures the observed pre-state, resets the per-step switches and effects.
begin_step :: proc(s: ^Sut, op: string, row: q.Row, hi: i64) -> bool {
	if !s.ready {
		fmt.eprintln("operation before init")
		return false
	}
	arg, ok := bounded(row, 0, hi)
	if !ok {return false}
	s.op = op
	s.arg = arg
	sub, fin, _, _ := gpu(s)
	s.pphase = i64(s.w.phase)
	s.psub = sub
	s.pfin = fin
	s.pfail = 1 if s.w.failure != .None else 0
	s.pstops = i64(s.w.stop_count)
	s.pwake = i64(s.w.wake_count)
	s.c0 = s.f.counts
	s.p0 = s.p
	s.p.reject_init = false
	s.p.close_in_init = false
	s.p.close_in_draw = false
	s.p.close_in_pointer = false
	s.p.draw_fails = false
	s.p.defer_in_draw = false
	s.p.defer_ok = false
	s.f.fail_acquire = false
	s.f.fail_prepare = false
	s.f.decision = .Draw
	return true
}

delta :: proc(fx: ^i64, bit: i64, n: int) {
	if n == 1 {
		fx^ |= bit
	} else if n > 1 {
		fx^ |= 1 << 20 // a repeated effect never matches the model
	}
}

end_step :: proc(s: ^Sut) {
	fx: i64
	d := proc(a, b: int) -> int {return a - b}
	delta(&fx, 1, d(s.p.inits, s.p0.inits))
	delta(&fx, 2, d(s.p.closes, s.p0.closes))
	delta(&fx, 4, d(s.p.draws, s.p0.draws))
	delta(&fx, 8, d(s.f.counts[.Loop_Wake], s.c0[.Loop_Wake]))
	delta(&fx, 16, d(s.f.counts[.Loop_Stop], s.c0[.Loop_Stop]))
	delta(&fx, 32, d(s.f.counts[.Display], s.c0[.Display]))
	delta(&fx, 64, d(s.f.counts[.Frame_Commit], s.c0[.Frame_Commit]))
	delta(&fx, 128, d(s.f.counts[.Quiesce], s.c0[.Quiesce]))
	delta(&fx, 256, d(s.p.pointers, s.p0.pointers))
	delta(&fx, 512, d(s.f.counts[.Detach], s.c0[.Detach]))
	delta(&fx, 1024, d(s.f.counts[.Close_Native], s.c0[.Close_Native]))
	delta(&fx, 2048, d(s.f.counts[.Frame_Begin], s.c0[.Frame_Begin]))
	s.fx = fx
}

// Completes outstanding GPU work and unwinds through the production path, so even a
// truncated trace releases everything it acquired.
destroy :: proc(s: ^Sut) {
	if !s.ready {
		return
	}
	for win.gpu_outstanding(&s.w.gpu) {
		win.fake_complete(&s.w, true)
	}
	if s.w.phase == .Starting || s.w.phase == .Live {
		win.window_request_close(&s.w)
	}
	if s.w.loop_active {
		win.window_loop_end(&s.w)
	}
	win.window_unwind_begin(&s.w)
	win.window_cleanup(&s.w)
	if s.w.double_release != 0 {
		fmt.eprintln("a slot was released twice")
	}
	win.fake_destroy(&s.f)
	s.ready = false
}

next_slot :: proc(s: ^Sut) -> win.Slot {
	return win.Slot(card(s.w.acquired))
}

// ---- actions ---------------------------------------------------------------------

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if arg, ok := bounded(row, 0, 0); !ok || arg != 0 {return false}
	destroy(s)
	s^ = {}
	win.fake_init(&s.f)
	s.ready = true
	s.op = "init"
	return true
}

act_begin :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "begin", row, 0) {return false}
	cfg := win.Config{title = "replay", width = 800, height = 600, backend = &s.f.b}
	ok := win.window_begin(&s.w, cfg, hooks(), &s.p, &s.f.b)
	end_step(s)
	return ok
}

act_acquire :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "acquire", row, 0) {return false}
	ok := win.window_acquire_next(&s.w)
	end_step(s)
	return ok
}

act_acquire_fail :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "acquire_fail", row, 0) {return false}
	s.f.fail_acquire = true
	s.f.fail_slot = next_slot(s)
	ok := !win.window_acquire_next(&s.w)
	s.f.fail_acquire = false
	end_step(s)
	return ok
}

act_init_ok :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "init_ok", row, 0) {return false}
	ok := win.window_enter_init(&s.w)
	end_step(s)
	return ok
}

act_init_reject :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "init_reject", row, 0) {return false}
	s.p.reject_init = true
	ok := !win.window_enter_init(&s.w)
	end_step(s)
	return ok
}

act_init_close :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "init_close", row, 0) {return false}
	s.p.close_in_init = true
	ok := !win.window_enter_init(&s.w)
	end_step(s)
	return ok
}

act_loop_start :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "loop_start", row, 1) {return false}
	s.f.fail_prepare = s.arg == 1
	ok := win.window_loop_begin(&s.w) == (s.arg == 0)
	end_step(s)
	return ok
}

act_invalidate :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "invalidate", row, 0) {return false}
	win.request_display(&s.w)
	end_step(s)
	return true
}

act_input :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "input", row, 0) {return false}
	win.window_deliver_pointer(&s.w, win.Pointer{kind = .Move, x = 1, y = 1})
	end_step(s)
	return true
}

act_skip :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "skip", row, 0) {return false}
	s.f.decision = .Skip
	win.window_frame_cycle(&s.w)
	end_step(s)
	return true
}

act_draw_ok :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "draw_ok", row, 0) {return false}
	win.window_frame_cycle(&s.w)
	end_step(s)
	return true
}

act_draw_defer :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "draw_defer", row, 0) {return false}
	eligible := s.w.callbacks && s.w.phase == .Live && !s.w.stopped && s.w.dirty && s.w.frame_deferral != .Waiting
	s.p.defer_in_draw = true
	outcome := win.window_frame_cycle(&s.w)
	end_step(s)
	begins := s.f.counts[.Frame_Begin] - s.c0[.Frame_Begin]
	abandons := s.f.counts[.Frame_Abandon] - s.c0[.Frame_Abandon]
	attaches := s.f.counts[.Frame_Attach] - s.c0[.Frame_Attach]
	commits := s.f.counts[.Frame_Commit] - s.c0[.Frame_Commit]
	if eligible {
		if !s.p.defer_ok || outcome != .Skipped || begins != 1 || abandons != 1 || attaches != 0 || commits != 0 {
			fmt.eprintfln(
				"  draw_defer (eligible): defer_ok=%v outcome=%v begins=%d abandons=%d attaches=%d commits=%d",
				s.p.defer_ok, outcome, begins, abandons, attaches, commits,
			)
			return false
		}
	} else {
		if s.p.defer_ok || outcome != .Idle || begins != 0 || abandons != 0 || attaches != 0 || commits != 0 {
			fmt.eprintfln(
				"  draw_defer (ineligible): defer_ok=%v outcome=%v begins=%d abandons=%d attaches=%d commits=%d",
				s.p.defer_ok, outcome, begins, abandons, attaches, commits,
			)
			return false
		}
	}
	return true
}

act_draw_fail :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "draw_fail", row, 0) {return false}
	s.p.draw_fails = true
	win.window_frame_cycle(&s.w)
	end_step(s)
	return true
}

act_draw_close :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "draw_close", row, 0) {return false}
	s.p.close_in_draw = true
	win.window_frame_cycle(&s.w)
	end_step(s)
	return true
}

act_request_close :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "request_close", row, 1) {return false}
	if s.arg == 0 {
		win.window_request_close(&s.w)
	} else {
		s.p.close_in_pointer = true
		win.window_deliver_pointer(&s.w, win.Pointer{kind = .Down, x = 1, y = 1})
	}
	end_step(s)
	return true
}

act_native_close :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "native_close", row, 0) {return false}
	win.window_native_closed(&s.w)
	end_step(s)
	return true
}

act_loop_return :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "loop_return", row, 0) {return false}
	win.window_loop_end(&s.w)
	end_step(s)
	return true
}

act_finish :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "finish", row, 1) {return false}
	win.fake_complete(&s.w, s.arg == 0)
	end_step(s)
	return true
}

act_poll :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "poll", row, 0) {return false}
	win.window_poll(&s.w)
	end_step(s)
	return true
}

act_unwind :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "unwind", row, 0) {return false}
	win.window_unwind_begin(&s.w)
	end_step(s)
	return true
}

act_drain_timeout :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "drain_timeout", row, 0) {return false}
	win.window_drain_timeout(&s.w)
	end_step(s)
	return true
}

act_cleanup :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "cleanup", row, 0) {return false}
	win.window_cleanup(&s.w)
	end_step(s)
	return true
}

// ---- comparison --------------------------------------------------------------------

compare :: proc(ok: ^bool, row: q.Row, name: string, actual: i64) {
	expected, decoded := q.integer(row[name])
	if !decoded {
		fmt.eprintfln("  malformed expectation for %s", name)
		ok^ = false
	} else if expected != actual {
		fmt.eprintfln("  field %s: expected %d, actual %d", name, expected, actual)
		ok^ = false
	}
}

b2i :: proc(b: bool) -> i64 {
	return 1 if b else 0
}

// Every modeled column, observed from the implementation and its fake backend only.
matches :: proc(s: ^Sut, row: q.Row) -> bool {
	ok := true
	if expected, is_str := row["op"].(string); !is_str || expected != s.op {
		fmt.eprintfln("  field op: expected %v, actual %s", row["op"], s.op)
		ok = false
	}
	sub, fin, comp, gf := gpu(s)
	compare(&ok, row, "arg", s.arg)
	compare(&ok, row, "phase", i64(s.w.phase))
	compare(&ok, row, "initE", b2i(s.w.init_entered))
	compare(&ok, row, "quiet", i64(s.p.quiet))
	compare(&ok, row, "closes", i64(s.w.close_calls))
	compare(&ok, row, "dirty", b2i(s.w.dirty))
	compare(&ok, row, "waiting", b2i(s.w.frame_deferral == .Waiting))
	compare(&ok, row, "depth", i64(s.w.depth))
	compare(&ok, row, "loop", b2i(s.w.loop_active))
	compare(&ok, row, "ever", b2i(s.w.loop_ever))
	compare(&ok, row, "wake", i64(s.w.wake_count))
	compare(&ok, row, "stops", i64(s.w.stop_count))
	compare(&ok, row, "failedFlag", b2i(s.w.failure != .None))
	compare(&ok, row, "acq", i64(transmute(u8)s.w.acquired))
	compare(&ok, row, "rel", i64(transmute(u8)s.w.released))
	compare(&ok, row, "sub", sub)
	compare(&ok, row, "fin", fin)
	compare(&ok, row, "comp", comp)
	compare(&ok, row, "gf", gf)
	compare(&ok, row, "nclosed", b2i(s.w.native_closed))
	compare(&ok, row, "ncl", i64(s.f.counts[.Close_Native]))
	compare(&ok, row, "fx", s.fx)
	compare(&ok, row, "pphase", s.pphase)
	compare(&ok, row, "psub", s.psub)
	compare(&ok, row, "pfin", s.pfin)
	compare(&ok, row, "pfail", s.pfail)
	compare(&ok, row, "pstops", s.pstops)
	compare(&ok, row, "pwake", s.pwake)
	if s.w.double_release != 0 {
		fmt.eprintln("  a slot was released twice")
		ok = false
	}
	if s.w.frame_deferral == .Requested || s.w.draw_depth != 0 {
		fmt.eprintfln("  leaked transient deferral state: deferral=%v draw_depth=%d", s.w.frame_deferral, s.w.draw_depth)
		ok = false
	}
	return ok
}

make_model :: proc() -> q.Model(Sut) {
	return q.Model(Sut) {
		selector = "op",
		actions  = {
			"init"          = act_init,
			"begin"         = act_begin,
			"acquire"       = act_acquire,
			"acquire_fail"  = act_acquire_fail,
			"init_ok"       = act_init_ok,
			"init_reject"   = act_init_reject,
			"init_close"    = act_init_close,
			"loop_start"    = act_loop_start,
			"invalidate"    = act_invalidate,
			"input"         = act_input,
			"skip"          = act_skip,
			"draw_ok"       = act_draw_ok,
			"draw_defer"    = act_draw_defer,
			"draw_fail"     = act_draw_fail,
			"draw_close"    = act_draw_close,
			"request_close" = act_request_close,
			"native_close"  = act_native_close,
			"loop_return"   = act_loop_return,
			"finish"        = act_finish,
			"poll"          = act_poll,
			"unwind"        = act_unwind,
			"drain_timeout" = act_drain_timeout,
			"cleanup"       = act_cleanup,
		},
		matches  = matches,
	}
}

// ---- negative test -------------------------------------------------------------------

// Builds the expected row of a successful `begin` from the independent model values and
// verifies that the comparator accepts it and rejects a mutated copy of one column.
negative :: proc(model: q.Model(Sut)) -> int {
	s: Sut
	defer destroy(&s)
	init_row := make(q.Row)
	defer delete(init_row)
	init_row["arg"] = i64(0)
	if !model.actions["init"](&s, init_row) {
		return 1
	}
	begin_row := make(q.Row)
	defer delete(begin_row)
	begin_row["op"] = "begin"
	begin_row["arg"] = i64(0)
	if !model.actions["begin"](&s, begin_row) {
		return 1
	}
	names := [?]string{
		"phase", "initE", "quiet", "closes", "dirty", "waiting", "depth", "loop", "ever", "wake", "stops", "failedFlag", "acq", "rel",
		"sub", "fin", "comp", "gf", "nclosed", "ncl", "fx", "pphase", "psub", "pfin", "pfail", "pstops", "pwake",
	}
	for n in names {
		begin_row[n] = i64(0)
	}
	begin_row["phase"] = i64(1) // the correct expectation after `begin`
	if !matches(&s, begin_row) {
		fmt.eprintln("negative test: the correct row was rejected")
		return 1
	}
	for n in names {
		saved := begin_row[n].(i64)
		begin_row[n] = saved + 1 // the deliberately mutated expected column
		rejected := !matches(&s, begin_row)
		begin_row[n] = saved
		if !rejected {
			fmt.eprintfln("negative test: mutating %s was not detected", n)
			return 1
		}
	}
	fmt.println("negative test: every mutated column was rejected")
	return 0
}

// ---- driver ---------------------------------------------------------------------------

replay_all :: proc(model: q.Model(Sut)) -> int {
	for path in os.args[1:] {
		s: Sut
		ok := q.replay(model, &s, path)
		destroy(&s) // unwind even a truncated trace before any nonzero exit
		free_all(context.temp_allocator)
		if !ok {
			fmt.eprintln("FAILED trace", path)
			return 1
		}
	}
	fmt.println("Replayed", len(os.args) - 1, "traces")
	return 0
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE... | --negative", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	model := make_model()
	code: int
	if os.args[1] == "--negative" {
		code = negative(model)
	} else {
		code = replay_all(model)
	}
	delete(model.actions)

	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		for _, entry in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location)
		}
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
