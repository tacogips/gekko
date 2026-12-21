#+test
package resident_unattended_replay

// Replay of the original Quint ITF traces of tests/resident_unattended/lifecycle.qnt against the
// SHIPPED unattended resident driver (window/resident_driver.odin through its rd_* boundaries and
// window/resident_unattended.odin) on the fake native backend.
//
// Odin reads the ITF file and supplies only the op name. The adapter in
// window/resident_unattended_hooks_test.odin scripts one environment fact, calls the production
// boundary and the observed columns are compared with the expected row, decoded exactly, on every
// row including init. Nothing is ever restored from the expected state.
//
// check.py runs the built test executable with the paths of the ITF files as positional arguments;
// the @(init) below saves them and shortens os.args before core:testing parses the command line.
// Every replayed row is printed as `<trace> <row> <op> v1 ... v15`. A mismatch is reported as
//   MISMATCH trace=<t> row=<n> op=<op> field=<f> expected=<e> actual=<a>
// Without -define:WINDOW_RESIDENT_UNATTENDED_TEST_HOOKS=true the test fails explicitly.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import q "../../../vendor/raven/quint-odin"
import win "../../../window"

HOOKS :: #config(WINDOW_RESIDENT_UNATTENDED_TEST_HOOKS, false)

g_paths: []string

@(init)
replay_save_args :: proc "contextless" () {
	if len(os.args) > 1 {
		g_paths = os.args[1:]
		os.args = os.args[:1]
	}
}

when HOOKS {
	g_trace: string
	g_row: int
	g_traces: int
	g_rows: int
	g_ops: [16]int // per op of OPS

	N_COLS :: 15
	KEYS := [N_COLS]string{"ph", "epoch", "quit", "lq", "lf", "wf", "ef", "out", "timed", "starts", "ended", "hc", "rel", "quar", "rf"}
	// `res` is the sixteenth column: the failure of the scope Result once the scope is Done.

	Sut :: struct {
		h:   ^win.Rdu_Harness,
		obs: win.Rdu_Observation,
		op:  string,
	}

	destroy :: proc(s: ^Sut) {
		if s.h != nil {
			win.rdu_test_destroy(s.h)
			free(s.h)
			s.h = nil
		}
	}

	columns :: proc(o: win.Rdu_Observation) -> [N_COLS + 1]i64 {
		return {o.ph, o.epoch, o.quit, o.lq, o.lf, o.wf, o.ef, o.out, o.timed, o.starts, o.ended, o.hc, o.rel, o.quar, o.rf, o.res}
	}

	column_name :: proc(i: int) -> string {
		if i < N_COLS {
			return KEYS[i]
		}
		return "res"
	}

	trace_name :: proc(path: string) -> string {
		base := path
		if i := strings.last_index_byte(path, '/'); i >= 0 {
			base = path[i + 1:]
		}
		if j := strings.index_byte(base, '.'); j >= 0 {
			base = base[:j]
		}
		return base
	}

	act_init :: proc(s: ^Sut, row: q.Row) -> bool {
		destroy(s)
		s.h = new(win.Rdu_Harness)
		win.rdu_test_reset(s.h)
		s.op = "init"
		s.obs = win.rdu_test_observe(s.h)
		g_row = 0
		return true
	}

	act_step :: proc(s: ^Sut, row: q.Row) -> bool {
		if s.h == nil || !s.h.ready {
			fmt.eprintfln("SCHEMA operation before init")
			return false
		}
		op, is_str := row["op"].(string)
		if !is_str {
			fmt.eprintfln("SCHEMA row %d: op is not a string", g_row + 1)
			return false
		}
		s.op = op
		if !win.rdu_test_step(s.h, op) {
			fmt.eprintfln("REFUSED stimulus op=%s at row %d of %s", op, g_row + 1, g_trace)
			return false
		}
		s.obs = win.rdu_test_observe(s.h)
		g_row += 1
		g_rows += 1
		for name, i in OPS {
			if name == op {
				g_ops[i] += 1
			}
		}
		fmt.printf("%s %d %s", g_trace, g_row, op)
		for v in columns(s.obs) {
			fmt.printf(" %d", v)
		}
		fmt.println()
		return true
	}

	matches :: proc(s: ^Sut, row: q.Row) -> bool {
		got := columns(s.obs)
		ok := true
		for i in 0 ..< N_COLS + 1 {
			name := column_name(i)
			want, parsed := q.integer(row[name])
			if !parsed {
				fmt.eprintfln("SCHEMA row %d of %s: %s is missing or not an exact integer", g_row, g_trace, name)
				ok = false
			} else if want != got[i] {
				fmt.eprintfln("MISMATCH trace=%s row=%d op=%s field=%s expected=%d actual=%d", g_trace, g_row, s.op, name, want, got[i])
				ok = false
			}
		}
		return ok
	}

	OPS := [?]string {
		"open", "open_reject", "open_bad", "submit", "complete", "close", "close_late", "stall", "quit", "step", "ended",
		"ended_quit", "exhaust", "violate", "timeout", "stale",
	}

	replay_all :: proc() -> bool {
		actions := make(map[string]proc(state: ^Sut, row: q.Row) -> bool)
		defer delete(actions)
		actions["init"] = act_init
		for name in OPS {
			actions[name] = act_step
		}
		model := q.Model(Sut){selector = "op", actions = actions, matches = matches}
		for path in g_paths {
			g_trace = trace_name(path)
			g_traces += 1
			s: Sut
			ok := q.replay(model, &s, path)
			destroy(&s)
			free_all(context.temp_allocator)
			if !ok {
				fmt.eprintfln("REPLAY FAILED %s", path)
				return false
			}
		}
		return true
	}
}

@(test)
replay_traces :: proc(t: ^testing.T) {
	when !HOOKS {
		testing.expect(t, false, "built without -define:WINDOW_RESIDENT_UNATTENDED_TEST_HOOKS=true")
	} else {
		if len(g_paths) == 0 {
			fmt.eprintfln("usage: <replay runner> TRACE.itf.json... (original Quint ITF files; no options)")
			testing.expect(t, false, "no trace given")
			return
		}
		for p in g_paths {
			if strings.has_prefix(p, "-") {
				fmt.eprintfln("unknown option %s", p)
				testing.expect(t, false, "unknown option")
				return
			}
		}
		if !testing.expect(t, replay_all(), "replay failed") {
			return
		}
		fmt.printfln("REPLAYED traces=%d rows=%d", g_traces, g_rows)
		fmt.printf("OPS")
		for name, i in OPS {
			fmt.printf(" %s=%d", name, g_ops[i])
		}
		fmt.println()
	}
}
