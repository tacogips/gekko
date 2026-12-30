#+feature dynamic-literals
package main

// Replay driver of the unattended window machine. It calls only the PRODUCTION decisions of
// window/unattended.odin (through `model_step`: unattended_turn_decide, unattended_stall_expired,
// cleanup_allowed, unattended_select_path, unattended_turn_effects). A separate consumer of the
// window package: nothing is restored or repaired from expected values. Every column of the Quint
// row, including the four desktop effects, is compared after every step.
//
//   replay itf TRACE...        replays Quint ITF traces
//
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import w "../../../window"

Sut :: struct {
	m:    w.Model,
	code: i64,
	fx:   w.Turn_Effects,
	unch: i64,
	pph:  i64,
}

g_steps: int
g_traces: int
g_ops: [w.Model_Op]int

apply :: proc(s: ^Sut, op: w.Model_Op, row: q.Row) -> bool {
	a, ok := q.integer(row["a"])
	if !ok {
		fmt.eprintln("  malformed argument a")
		return false
	}
	before := s.m
	s.pph = i64(s.m.phase)
	code, fx := w.model_step(&s.m, op, int(a))
	s.code = i64(code)
	s.fx = fx
	// Delivery bookkeeping is not session state: an idle poll must leave the rest unchanged.
	after := s.m
	after.services, after.delivered = before.services, before.delivered
	s.unch = 1 if after == before else 0
	g_ops[op] += 1
	g_steps += 1
	return true
}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	s^ = Sut{unch = 1}
	return true
}
act_request :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Request, row)}
act_turn :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Turn, row)}
act_complete :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Complete, row)}
act_stall :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Idle_Stall, row)}
act_close :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Close, row)}
act_unwind :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Unwind, row)}
act_cleanup :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Cleanup, row)}
act_probe :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Probe, row)}
act_service :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Service, row)}
act_gpufail :: proc(s: ^Sut, row: q.Row) -> bool {return apply(s, .Gpu_Fail, row)}

cmp_int :: proc(ok: ^bool, row: q.Row, key: string, got: i64) {
	want, parsed := q.integer(row[key])
	if !parsed {
		fmt.eprintfln("  field %s: missing or malformed", key)
		ok^ = false
	} else if want != got {
		fmt.eprintfln("  field %s: model %d, production %d", key, want, got)
		ok^ = false
	}
}

b2i :: proc(b: bool) -> i64 {
	return 1 if b else 0
}

failure_code :: proc(f: w.Failure) -> i64 {
	#partial switch f {
	case .None:
		return 0
	case .Stalled:
		return 1
	case .Gpu:
		return 2
	}
	return 9
}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	ok := true
	m := &s.m
	cmp_int(&ok, row, "ph", i64(m.phase))
	cmp_int(&ok, row, "out", i64(m.outstanding))
	cmp_int(&ok, row, "com", i64(m.commits))
	cmp_int(&ok, row, "cls", i64(m.closes))
	cmp_int(&ok, row, "dirty", b2i(m.dirty))
	cmp_int(&ok, row, "pend", b2i(m.pending))
	cmp_int(&ok, row, "wait", b2i(m.waiting))
	cmp_int(&ok, row, "flt", failure_code(m.failure))
	cmp_int(&ok, row, "path", i64(m.path))
	cmp_int(&ok, row, "miss", i64(m.probe_misses))
	cmp_int(&ok, row, "svc", i64(m.services))
	cmp_int(&ok, row, "dlv", b2i(m.delivered))
	cmp_int(&ok, row, "code", s.code)
	cmp_int(&ok, row, "unch", s.unch)
	cmp_int(&ok, row, "pph", s.pph)
	cmp_int(&ok, row, "fr", b2i(s.fx.front))
	cmp_int(&ok, row, "ac", b2i(s.fx.activate))
	cmp_int(&ok, row, "od", b2i(s.fx.order))
	cmp_int(&ok, row, "rl", b2i(s.fx.run_loop))
	return ok
}

itf :: proc(paths: []string) -> int {
	model := q.Model(Sut) {
		selector = "op",
		actions = {
			"init" = act_init, "request" = act_request, "turn" = act_turn, "complete" = act_complete,
			"stall" = act_stall, "close" = act_close, "unwind" = act_unwind, "cleanup" = act_cleanup,
			"probe" = act_probe, "service" = act_service, "gpufail" = act_gpufail,
		},
		matches = matches,
	}
	defer delete(model.actions)
	for path in paths {
		s: Sut
		before := g_steps
		ok := q.replay(model, &s, path)
		fmt.printfln("TRACE %s steps=%d", path, g_steps - before)
		if !ok || g_steps == before {
			fmt.eprintln("FAILED trace", path)
			return 1
		}
		g_traces += 1
	}
	return 0
}

main :: proc() {
	named := len(os.args) > 1 && os.args[1] == "itf"
	if len(os.args) < (3 if named else 2) {
		fmt.eprintfln("usage: %s [itf] TRACE...", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	code := itf(os.args[2 if named else 1:])
	if code == 0 {
		fmt.printfln("REPLAY traces=%d steps=%d", g_traces, g_steps)
		fmt.printf("OPS")
		for op in w.Model_Op {
			fmt.printf(" %v=%d", op, g_ops[op])
		}
		fmt.println()
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
