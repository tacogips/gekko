#+feature dynamic-literals
package main

// Relative-import replay for window/backdrop/appearance.qnt. Drives the
// portable production decisions in window/backdrop (resolve, refresh,
// setup tokens, snapshot) from op and arg alone, and compares every Quint
// column including fx and beforeDepth on every row.
//
// Build/run via: RAVEN_RUNNER=window/backdrop/replay .raven/raven quint test
//   window/backdrop/appearance.qnt safe 100 60 12345
// Directed: --directed (trackingFailureTest and nativeTest expectations)
// Negative: --negative (a mutated expected column must be rejected)

import "core:fmt"
import "core:mem"
import "core:os"
import bd ".."
import q "../../../vendor/raven/quint-odin"

Sut :: struct {
	op:           string,
	arg:          i64,
	phase:        i64,
	req:          i64,
	reduced:      i64,
	supported:    i64,
	title:        i64,
	plan:         i64,
	mode:         i64,
	reason:       i64,
	chrome:       i64,
	got:          i64,
	freed:        i64,
	committed:    i64,
	failed:       i64,
	nativeClosed: i64,
	closes:       i64,
	fx:           i64,
	beforeDepth:  i64,
}

depth :: proc(s: ^Sut) -> i64 {
	return s.got - s.freed
}

total :: proc(plan: i64) -> i64 {
	return i64(bd.setup_count(bd.Surface(plan)))
}

token_at :: proc(s: ^Sut, depth1: i64) -> i64 {
	tok, ok := bd.setup_token(bd.Surface(s.plan), int(depth1 - 1))
	if !ok {return -1}
	return i64(tok)
}

// Sets op/arg/fx while recording the depth before this action:
// call before mutating got/freed for take/drop.
begin_action :: proc(s: ^Sut, op: string, arg, fx: i64) {
	s.beforeDepth = depth(s)
	s.op = op
	s.arg = arg
	s.fx = fx
}

int_arg :: proc(row: q.Row, lo, hi: i64) -> (i64, bool) {
	v, ok := q.integer(row["arg"])
	return v, ok && v >= lo && v <= hi
}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	if arg, ok := int_arg(row, 0, 0); !ok || arg != 0 {return false}
	s^ = {}
	s.op = "init"
	return true
}

act_open :: proc(s: ^Sut, row: q.Row) -> bool {
	k, ok := int_arg(row, 0, 23)
	if !ok {return false}
	if !(s.phase == 0 || s.phase == 5) {return false}
	r := k % 3
	red := (k / 3) % 2
	cap := (k / 6) % 2
	title := k / 12
	cand := bd.resolve({bd.Surface(r), title == 1}, red == 1, cap == 1)
	before := depth(s)
	s.phase = 1
	s.req = r
	s.reduced = red
	s.supported = cap
	s.title = title
	s.plan = i64(cand.surface)
	s.mode = i64(cand.surface)
	s.reason = i64(cand.fallback)
	s.chrome = 1 if cand.transparent_titlebar else 0
	s.got = 0
	s.freed = 0
	s.committed = 0
	s.failed = 0
	s.nativeClosed = 0
	s.closes = 0
	s.beforeDepth = before
	s.op = "open"
	s.arg = k
	s.fx = 0
	return true
}

act_take :: proc(s: ^Sut, row: q.Row) -> bool {
	if _, ok := int_arg(row, 0, 0); !ok {return false}
	if !(s.phase == 1 && s.got < total(s.plan)) {return false}
	begin_action(s, "take", 0, 0)
	s.got += 1
	s.fx = token_at(s, s.got)
	return true
}

act_commit :: proc(s: ^Sut, row: q.Row) -> bool {
	if _, ok := int_arg(row, 0, 0); !ok {return false}
	if !(s.phase == 1 && s.got == total(s.plan)) {return false}
	begin_action(s, "commit", 0, 0)
	// Production publication gate over the candidate for this attempt.
	cand := candidate_of(s)
	_, pub := bd.snapshot(cand, int(s.got), true)
	if !pub {return false}
	s.phase = 2
	s.committed = 1
	return true
}

candidate_of :: proc(s: ^Sut) -> bd.Appearance {
	return {valid = true, surface = bd.Surface(s.mode), transparent_titlebar = s.chrome == 1, fallback = bd.Backdrop_Fallback(s.reason)}
}

act_fail :: proc(s: ^Sut, row: q.Row) -> bool {
	if _, ok := int_arg(row, 0, 0); !ok {return false}
	if !(s.phase == 1 || s.phase == 2) {return false}
	begin_action(s, "fail", 0, 0)
	s.phase = 3
	s.failed = 1
	return true
}

act_reduce :: proc(s: ^Sut, row: q.Row) -> bool {
	if _, ok := int_arg(row, 0, 0); !ok {return false}
	if !(s.phase == 2 && s.mode != 0) {return false}
	begin_action(s, "reduce", 0, 8)
	next := bd.refresh(candidate_of(s), true)
	s.reduced = 1
	s.mode = i64(next.surface)
	s.reason = i64(next.fallback)
	s.chrome = 1 if next.transparent_titlebar else 0
	return true
}

act_stop :: proc(s: ^Sut, row: q.Row) -> bool {
	arg, ok := int_arg(row, 0, 1)
	if !ok {return false}
	if s.phase != 2 {return false}
	begin_action(s, "stop", arg, 0)
	s.phase = 3
	s.nativeClosed = arg
	return true
}

act_drain :: proc(s: ^Sut, row: q.Row) -> bool {
	if _, ok := int_arg(row, 0, 0); !ok {return false}
	if s.phase != 3 {return false}
	begin_action(s, "drain", 0, 0)
	s.phase = 4
	return true
}

act_drop :: proc(s: ^Sut, row: q.Row) -> bool {
	if _, ok := int_arg(row, 0, 0); !ok {return false}
	d := depth(s)
	if !(s.phase == 4 && d > 0) {return false}
	begin_action(s, "drop", 0, 10 + token_at(s, d))
	s.freed += 1
	if d == 1 && s.nativeClosed == 0 {
		s.closes = 1
	}
	return true
}

act_finish :: proc(s: ^Sut, row: q.Row) -> bool {
	if _, ok := int_arg(row, 0, 0); !ok {return false}
	if !((s.phase == 4 || s.phase == 5) && depth(s) == 0) {return false}
	begin_action(s, "finish", 0, 0)
	s.phase = 5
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
	compare(&ok, row, "phase", s.phase)
	compare(&ok, row, "req", s.req)
	compare(&ok, row, "reduced", s.reduced)
	compare(&ok, row, "supported", s.supported)
	compare(&ok, row, "title", s.title)
	compare(&ok, row, "plan", s.plan)
	compare(&ok, row, "mode", s.mode)
	compare(&ok, row, "reason", s.reason)
	compare(&ok, row, "chrome", s.chrome)
	compare(&ok, row, "got", s.got)
	compare(&ok, row, "freed", s.freed)
	compare(&ok, row, "committed", s.committed)
	compare(&ok, row, "failed", s.failed)
	compare(&ok, row, "nativeClosed", s.nativeClosed)
	compare(&ok, row, "closes", s.closes)
	compare(&ok, row, "fx", s.fx)
	compare(&ok, row, "beforeDepth", s.beforeDepth)
	return ok
}

make_model :: proc() -> q.Model(Sut) {
	return q.Model(Sut){
		selector = "op",
		actions = {
			"init"   = act_init,
			"open"   = act_open,
			"take"   = act_take,
			"commit" = act_commit,
			"fail"   = act_fail,
			"reduce" = act_reduce,
			"stop"   = act_stop,
			"drain"  = act_drain,
			"drop"   = act_drop,
			"finish" = act_finish,
		},
		matches = matches,
	}
}

// ---- directed runs (expectations transcribed from appearance.qnt) ----------------

drow :: proc(arg: i64) -> q.Row {
	row := make(q.Row)
	row["arg"] = arg
	return row
}

directed :: proc(model: q.Model(Sut)) -> int {
	s: Sut
	fail := proc(cond: bool, what: string) -> bool {
		if !cond {fmt.eprintfln("directed check failed:", what)}
		return cond
	}
	step :: proc(model: q.Model(Sut), s: ^Sut, op: string, arg: i64) -> bool {
		row := drow(arg)
		defer delete(row)
		return model.actions[op](s, row)
	}
	ok := true
	// trackingFailureTest
	{
		s = {}
		ok &= fail(step(model, &s, "init", 0), "init")
		ok &= fail(step(model, &s, "open", 1) && s.plan == 1, "open transparent plan")
		for _ in 0 ..< 5 {ok &= fail(step(model, &s, "take", 0), "take to content")}
		ok &= fail(s.fx == 7 && s.phase == 1 && s.committed == 0, "token 7 held, uncommitted")
		ok &= fail(step(model, &s, "fail", 0), "reject after attachment")
		ok &= fail(step(model, &s, "drain", 0), "drain")
		for fx in ([5]i64{17, 16, 13, 12, 11}) {
			ok &= fail(step(model, &s, "drop", 0) && s.fx == fx, "drop releases deep-first")
		}
		ok &= fail(step(model, &s, "finish", 0), "finish")
		ok &= fail(s.failed == 1 && s.committed == 0 && s.closes == 1, "tracking failure closes=1, never committed")
		ok &= fail(step(model, &s, "open", 0), "reopen solid")
		for _ in 0 ..< 3 {ok &= fail(step(model, &s, "take", 0), "take solid")}
		ok &= fail(step(model, &s, "commit", 0), "commit solid")
		ok &= fail(step(model, &s, "fail", 0), "post-commit failure")
		ok &= fail(s.committed == 1 && s.failed == 1, "commit survives later failure")
	}
	// nativeTest (blurred downgrade, native close)
	{
		s = {}
		ok &= fail(step(model, &s, "init", 0), "init2")
		ok &= fail(step(model, &s, "open", 20) && s.plan == 2 && s.chrome == 1, "open blurred")
		for _ in 0 ..< 7 {ok &= fail(step(model, &s, "take", 0), "take blurred")}
		ok &= fail(step(model, &s, "commit", 0) && s.committed == 1, "commit blurred")
		ok &= fail(step(model, &s, "reduce", 0) && s.mode == 0 && s.plan == 2 && s.fx == 8, "live downgrade keeps plan")
		ok &= fail(step(model, &s, "stop", 1), "native stop")
		ok &= fail(step(model, &s, "drain", 0), "drain2")
		for fx in ([7]i64{17, 16, 15, 14, 13, 12, 11}) {
			ok &= fail(step(model, &s, "drop", 0) && s.fx == fx, "drop blurred deep-first")
		}
		ok &= fail(step(model, &s, "finish", 0), "finish2")
		ok &= fail(s.closes == 0 && s.freed == 7, "native close: no explicit close, all released")
	}
	// effectFailureTest: partial blurred prefix unwinds deep-first,
	// finish is idempotent, closes == 1, reopening starts empty.
	{
		s = {}
		ok &= fail(step(model, &s, "init", 0), "init3")
		ok &= fail(step(model, &s, "open", 20), "open3")
		for _ in 0 ..< 3 {ok &= fail(step(model, &s, "take", 0), "take3")}
		ok &= fail(step(model, &s, "fail", 0) && depth(&s) == 3, "partial prefix depth 3")
		ok &= fail(step(model, &s, "drain", 0), "drain3")
		for fx in ([3]i64{13, 12, 11}) {
			ok &= fail(step(model, &s, "drop", 0) && s.fx == fx, "deepest token first")
		}
		ok &= fail(step(model, &s, "finish", 0), "finish3")
		ok &= fail(step(model, &s, "finish", 0), "finish3 idempotent repeat")
		ok &= fail(s.closes == 1, "effect failure closes=1")
		ok &= fail(step(model, &s, "open", 1) && s.plan == 1 && s.freed == 0, "reopen transparent empty")
	}
	// attachmentFailureTest: six of seven blurred tokens held, then
	// rejected; drops release 6,5 then the rest, freed == 6.
	{
		s = {}
		ok &= fail(step(model, &s, "init", 0), "init4")
		ok &= fail(step(model, &s, "open", 8) && s.plan == 2 && s.chrome == 0, "open4 blurred no chrome")
		for _ in 0 ..< 6 {ok &= fail(step(model, &s, "take", 0), "take4")}
		ok &= fail(step(model, &s, "fail", 0), "reject4")
		ok &= fail(step(model, &s, "drain", 0), "drain4")
		ok &= fail(step(model, &s, "drop", 0) && s.fx == 16, "drop token 6 first")
		ok &= fail(step(model, &s, "drop", 0) && s.fx == 15, "drop token 5 second")
		for _ in 0 ..< 4 {ok &= fail(step(model, &s, "drop", 0), "drop4 rest")}
		ok &= fail(step(model, &s, "finish", 0), "finish4")
		ok &= fail(s.freed == 6 && s.failed == 1 && s.committed == 0, "attachment failure accounting")
	}
	// deniedTest: unsupported material, then reduced transparency;
	// both resolve solid with chrome off and no explicit close.
	{
		s = {}
		ok &= fail(step(model, &s, "init", 0), "init5")
		ok &= fail(step(model, &s, "open", 14) && s.reason == 2 && s.chrome == 0 && s.plan == 0, "denied unsupported")
		ok &= fail(step(model, &s, "fail", 0), "reject5")
		ok &= fail(step(model, &s, "drain", 0), "drain5")
		ok &= fail(step(model, &s, "finish", 0), "finish5")
		ok &= fail(s.closes == 0, "denied closes=0")
		ok &= fail(step(model, &s, "open", 17) && s.reason == 1 && s.plan == 0, "denied reduced reopen")
	}
	if !ok {return 1}
	fmt.println("directed: effectFailureTest attachmentFailureTest deniedTest trackingFailureTest nativeTest ok")
	return 0
}

negative :: proc(model: q.Model(Sut)) -> int {
	s: Sut
	init_row := drow(0)
	defer delete(init_row)
	if !model.actions["init"](&s, init_row) {return 1}
	open_row := drow(20)
	open_row["op"] = "open"
	defer delete(open_row)
	if !model.actions["open"](&s, open_row) {return 1}
	names := [?]string{"arg", "phase", "req", "reduced", "supported", "title", "plan", "mode", "reason", "chrome", "got", "freed", "committed", "failed", "nativeClosed", "closes", "fx", "beforeDepth"}
	for n in names {open_row[n] = i64(0)}
	open_row["arg"] = 20
	open_row["phase"] = 1
	open_row["req"] = 2
	open_row["supported"] = 1
	open_row["title"] = 1
	open_row["plan"] = 2
	open_row["mode"] = 2
	open_row["chrome"] = 1
	if !matches(&s, open_row) {
		fmt.eprintln("negative test: the correct row was rejected")
		return 1
	}
	for n in names {
		saved := open_row[n].(i64)
		open_row[n] = saved + 1
		rejected := !matches(&s, open_row)
		open_row[n] = saved
		if !rejected {
			fmt.eprintfln("negative test: mutating %s was not detected", n)
			return 1
		}
	}
	fmt.println("negative test: every mutated column was rejected")
	return 0
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintfln("usage: %s TRACE... | --directed | --negative", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	model := make_model()
	code: int
	if os.args[1] == "--directed" {
		code = directed(model)
	} else if os.args[1] == "--negative" {
		code = negative(model)
	} else {
		for path in os.args[1:] {
			s: Sut
			ok := q.replay(model, &s, path)
			free_all(context.temp_allocator)
			if !ok {
				fmt.eprintln("FAILED trace", path)
				code = 1
				break
			}
		}
		if code == 0 {fmt.println("Replayed", len(os.args) - 1, "traces")}
	}
	delete(model.actions)
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
