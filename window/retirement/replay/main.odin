#+feature dynamic-literals
package main

// Replay runner for window/retirement/lifetime.qnt. Drives the production
// decision package (window/retirement `start`/`step`) from each trace row's
// op and arg alone, maintaining the callback environment counters itself.
// Expected state is never read back into the driver; `matches` compares
// every column on every row. Exit codes: 0 ok, 1 replay failure, 2 usage,
// 3 memory error.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import retdec ".."

Sut :: struct {
	ready:         bool,
	closed:        bool,
	dec:           retdec.State,
	sub:           i64,
	active:        i64,
	fin:           i64,
	errors:        i64,
	notices:       i64,
	releases:      i64,
	destroys:      i64,
	op:            string,
	arg:           i64,
	fx:            i64,
	prev:          i64,
	frozen:        i64,
	prior_timed:   i64,
	prior_fin:     i64,
}

// Stage mapping: 0 live before close, then decision phase + 1.
stage_of :: proc(s: ^Sut) -> i64 {
	if !s.closed {
		return 0
	}
	if s.dec.phase == .Releasing {
		return 2
	}
	if s.dec.phase == .Done {
		return 3
	}
	return 1
}

debt_of :: proc(s: ^Sut) -> i64 {
	return i64(s.dec.debt) if s.closed else 0
}

timed_of :: proc(s: ^Sut) -> i64 {
	return 1 if s.closed && s.dec.timed else 0
}

bounded :: proc(row: q.Row, lo, hi: i64) -> (i64, bool) {
	v, ok := q.integer(row["arg"])
	if !ok || v < lo || v > hi {
		fmt.eprintfln("bad argument arg (want %d..%d)", lo, hi)
		return 0, false
	}
	return v, true
}

// Captures the previous-value columns from observed pre-step state only.
begin_step :: proc(s: ^Sut, op: string, row: q.Row, hi: i64) -> bool {
	if !s.ready {
		fmt.eprintln("operation before init")
		return false
	}
	arg, ok := bounded(row, 0, hi)
	if !ok {return false}
	s.op = op
	s.arg = arg
	s.fx = 0
	s.prev = stage_of(s)
	s.frozen = s.sub
	s.prior_timed = timed_of(s)
	s.prior_fin = s.fin
	return true
}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if arg, ok := bounded(row, 0, 0); !ok || arg != 0 {return false}
	s^ = {}
	s.ready = true
	s.op = "init"
	return true
}

act_submit :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "submit", row, 0) {return false}
	if !s.closed && s.sub < 2 {
		s.sub += 1
	}
	return true
}

act_close :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "close", row, 0) {return false}
	if !s.closed {
		s.closed = true
		s.notices += 1
		s.dec = retdec.start(u32(s.sub))
	}
	return true
}

act_enter :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "enter", row, 0) {return false}
	if s.active + s.fin < s.sub {
		s.active += 1
	}
	return true
}

act_finish :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "finish", row, 1) {return false}
	if s.active > 0 {
		s.active -= 1
		s.fin += 1
		s.errors += s.arg
	}
	return true
}

act_sample :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "sample", row, 3) {return false}
	if s.closed {
		remaining := s.sub - s.fin
		if remaining < 0 {
			remaining = 0
		}
		expired := s.arg % 2 == 1 // bit 0
		ready := s.arg >= 2 // bit 1, masked by the decision at positive debt
		next, fx := retdec.step(s.dec, retdec.sample(u32(remaining), expired, ready))
		s.dec = next
		s.fx = i64(retdec.vector_effect(fx))
		if fx == .Release {
			s.releases += 1
		}
	}
	return true
}

act_returned :: proc(s: ^Sut, row: q.Row) -> bool {
	if !begin_step(s, "returned", row, 0) {return false}
	if s.closed {
		next, fx := retdec.step(s.dec, retdec.returned())
		s.dec = next
		s.fx = i64(retdec.vector_effect(fx))
		if fx == .Destroy {
			s.destroys += 1
		}
	}
	return true
}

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

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	ok := true
	if expected, is_str := row["op"].(string); !is_str || expected != s.op {
		fmt.eprintfln("  field op: expected %v, actual %s", row["op"], s.op)
		ok = false
	}
	compare(&ok, row, "arg", s.arg)
	compare(&ok, row, "fx", s.fx)
	compare(&ok, row, "stage", stage_of(s))
	compare(&ok, row, "sub", s.sub)
	compare(&ok, row, "active", s.active)
	compare(&ok, row, "fin", s.fin)
	compare(&ok, row, "errors", s.errors)
	compare(&ok, row, "debt", debt_of(s))
	compare(&ok, row, "timed", timed_of(s))
	compare(&ok, row, "notices", s.notices)
	compare(&ok, row, "releases", s.releases)
	compare(&ok, row, "destroys", s.destroys)
	compare(&ok, row, "prev", s.prev)
	compare(&ok, row, "frozen", s.frozen)
	compare(&ok, row, "priorTimed", s.prior_timed)
	compare(&ok, row, "priorFin", s.prior_fin)
	return ok
}

make_model :: proc() -> q.Model(Sut) {
	return q.Model(Sut) {
		selector = "op",
		actions = {
			"init" = act_init,
			"submit" = act_submit,
			"close" = act_close,
			"enter" = act_enter,
			"finish" = act_finish,
			"sample" = act_sample,
			"returned" = act_returned,
		},
		matches = matches,
	}
}

// ---- directed witnesses and negative test ----------------------------------------

arg_row :: proc(arg: i64) -> q.Row {
	row := make(q.Row)
	row["arg"] = arg
	return row
}

apply :: proc(model: q.Model(Sut), s: ^Sut, op: string, arg: i64) -> bool {
	row := arg_row(arg)
	defer delete(row)
	return model.actions[op](s, row)
}

directed :: proc(model: q.Model(Sut)) -> int {
	s: Sut
	fail := proc(msg: string) -> int {
		fmt.eprintfln("directed: %s", msg)
		return 1
	}
	// lateTest: expiry at positive debt, late error finish, then discharge.
	seq1 := [7][2]any{
		{"init", i64(0)}, {"submit", i64(0)}, {"submit", i64(0)},
		{"enter", i64(0)}, {"enter", i64(0)}, {"close", i64(0)}, {"sample", i64(1)},
	}
	for step in seq1 {
		if !apply(model, &s, step[0].(string), step[1].(i64)) {return fail("lateTest step rejected")}
	}
	if !(s.active == 2 && timed_of(&s) == 1 && stage_of(&s) == 1) {return fail("lateTest expiry state")}
	if !apply(model, &s, "finish", 0) {return fail("lateTest finish")}
	if !apply(model, &s, "sample", 2) {return fail("lateTest sample")}
	if !(debt_of(&s) == 1 && s.fx == 0) {return fail("lateTest partial debt masks consent")}
	if !apply(model, &s, "finish", 1) {return fail("lateTest finish error")}
	if !apply(model, &s, "sample", 0) {return fail("lateTest zero sample")}
	if !(s.errors == 1 && debt_of(&s) == 0 && stage_of(&s) == 1) {return fail("lateTest deferral at zero")}
	if !apply(model, &s, "sample", 2) {return fail("lateTest consent")}
	if s.fx != 1 {return fail("lateTest release effect")}
	if !apply(model, &s, "returned", 0) {return fail("lateTest returned")}
	if !apply(model, &s, "returned", 0) {return fail("lateTest repeated returned")}
	if !(timed_of(&s) == 1 && s.destroys == 1 && stage_of(&s) == 3) {return fail("lateTest destroyed once")}
	// hostTest: deferral with no timeout, repeated close and submit are inert.
	seq2 := [8][2]any{
		{"init", i64(0)}, {"submit", i64(0)}, {"enter", i64(0)}, {"finish", i64(0)},
		{"close", i64(0)}, {"sample", i64(0)}, {"close", i64(0)}, {"submit", i64(0)},
	}
	for step in seq2 {
		if !apply(model, &s, step[0].(string), step[1].(i64)) {return fail("hostTest step rejected")}
	}
	if !(s.releases == 0 && s.sub == 1 && timed_of(&s) == 0) {return fail("hostTest deferral state")}
	if !apply(model, &s, "sample", 2) {return fail("hostTest consent")}
	if !apply(model, &s, "returned", 0) {return fail("hostTest returned")}
	if !(stage_of(&s) == 3 && timed_of(&s) == 0) {return fail("hostTest destroyed without timeout")}
	fmt.println("directed: lateTest and hostTest ok")
	return 0
}

negative :: proc(model: q.Model(Sut)) -> int {
	s: Sut
	init_row := arg_row(0)
	defer delete(init_row)
	if !model.actions["init"](&s, init_row) {return 1}
	row := make(q.Row)
	defer delete(row)
	row["op"] = "submit"
	row["arg"] = i64(0)
	if !model.actions["submit"](&s, row) {return 1}
	row["op"] = "close"
	row["arg"] = i64(0)
	if !model.actions["close"](&s, row) {return 1}
	names := [?]string{
		"arg", "fx", "stage", "sub", "active", "fin", "errors", "debt", "timed",
		"notices", "releases", "destroys", "prev", "frozen", "priorTimed", "priorFin",
	}
	for n in names {
		row[n] = i64(0)
	}
	row["stage"] = i64(1)
	row["sub"] = i64(1)
	row["debt"] = i64(1)
	row["notices"] = i64(1)
	row["frozen"] = i64(1)
	if !matches(&s, row) {
		fmt.eprintln("negative test: the correct row was rejected")
		return 1
	}
	for n in names {
		saved := row[n].(i64)
		row[n] = saved + 1 // deliberately corrupted observable
		rejected := !matches(&s, row)
		row[n] = saved
		if !rejected {
			fmt.eprintfln("negative test: mutating %s was not detected", n)
			return 1
		}
	}
	fmt.println("negative test: every mutated column was rejected")
	return 0
}

// ---- driver ------------------------------------------------------------------------

replay_all :: proc(model: q.Model(Sut)) -> int {
	for path in os.args[1:] {
		s: Sut
		ok := q.replay(model, &s, path)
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
		fmt.eprintfln("usage: %s TRACE... | --negative | --directed", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	model := make_model()
	code: int
	switch os.args[1] {
	case "--negative":
		code = negative(model)
	case "--directed":
		code = directed(model)
	case:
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
