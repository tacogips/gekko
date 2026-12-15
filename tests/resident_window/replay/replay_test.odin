#+test
package resident_replay

// Replay of the original Quint ITF traces of tests/resident_window/lifecycle.qnt against the REAL
// production decisions of window/resident_driver.odin (`res_step` through the `rd_*`
// procedures, on the fake native backend).
//
// The runner is a q.Model of vendor/raven/quint-odin with the selector `op`. check.py invokes the
// built test executable with the absolute paths of the ITF files as positional arguments; the
// replay-only @(init) below saves that slice and shortens os.args to argv[0] before
// core:testing looks at the command line. No environment manifest, no fallback trace text.
//
// Odin reads the ITF file and supplies only the inputs (the op and its integer argument) to
// production. `matches` then compares all 37 columns observed from production (the Window, the
// fake backend's ledger and the hook probe) with the expected row, decoded exactly with
// q.integer, on every row including init. Nothing is ever restored from the expected state.
// Every non-init, non-stutter row is also printed as
//   <trace> <row> <op> <arg> v1 ... v37
// so that check.py can compare the Odin rows pairwise with the Lean fold of the same inputs.
//
// Rejections (each with its own diagnostic on stderr): empty input, an unknown option, an unknown
// op, an unreadable or malformed file, a missing or non-integer field, an unexpected field,
// an unknown initial state, a refused stimulus and a mismatching column (`MISMATCH`).
//
// Without -define:WINDOW_RESIDENT_TEST_HOOKS=true the window package has no adapter and the test
// fails explicitly, so a build that forgot the define can never pass.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import q "../../../vendor/raven/quint-odin"
import win "../../../window"

HOOKS :: #config(WINDOW_RESIDENT_TEST_HOOKS, false)

g_paths: []string

// Saves the positional trace paths and hides them from core:testing.
@(init)
replay_save_args :: proc "contextless" () {
	if len(os.args) > 1 {
		g_paths = os.args[1:]
		os.args = os.args[:1]
	}
}

when HOOKS {
	g_trace: string // name of the trace being replayed
	g_row: int // rows of the current trace so far (init is row 0)
	g_traces: int
	g_rows: int // printed rows over all traces

	N_STATE :: 26
	N_COLS :: 37

	// The fields of the Quint state record `S`, in the column order of the printed rows.
	ST_KEYS := [N_STATE]string {
		"ph", "ehi", "elo", "quit", "xf", "starts", "retires", "begun", "initE", "up", "acq", "rel", "stopped",
		"reason", "err", "ncl", "det", "out", "depth", "timed", "hc", "nc", "ended", "upd", "endR", "endE",
	}

	// The previous-value columns and the state field of the previous record that each comes from.
	PREV_NAMES := [10]string{"pph", "pquit", "preason", "perr", "pstarts", "pretires", "pended", "pupd", "pehi", "pelo"}
	PREV_KEYS := [10]string{"ph", "quit", "reason", "err", "starts", "retires", "ended", "upd", "ehi", "elo"}

	Sut :: struct {
		h:       ^win.Resident_Harness,
		obs:     win.Resident_Observation,
		op:      string, // applied op (owned by the parsed trace)
		arg:     i64,
		stutter: bool,
	}

	destroy :: proc(s: ^Sut) {
		if s.h != nil {
			win.resident_test_destroy(s.h)
			free(s.h)
			s.h = nil
		}
	}

	columns :: proc(o: win.Resident_Observation) -> [N_COLS]i64 {
		return {
			o.ph, o.ehi, o.elo, o.quit, o.xf, o.starts, o.retires, o.begun, o.init_e, o.up,
			o.acq, o.rel, o.stopped, o.reason, o.err, o.ncl, o.det, o.out, o.depth, o.timed,
			o.hc, o.nc, o.ended, o.upd, o.end_r, o.end_e, o.fx,
			o.pph, o.pquit, o.preason, o.perr, o.pstarts, o.pretires, o.pended, o.pupd, o.pehi, o.pelo,
		}
	}

	column_name :: proc(i: int) -> string {
		if i < N_STATE {
			return ST_KEYS[i]
		}
		if i == N_STATE {
			return "fx"
		}
		return PREV_NAMES[i - N_STATE - 1]
	}

	emit :: proc(trace: string, n: int, op: string, arg: i64, o: win.Resident_Observation) {
		fmt.printf("%s %d %s %d", trace, n, op, arg)
		vals := columns(o)
		for v in vals {
			fmt.printf(" %d", v)
		}
		fmt.println()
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

	// ---- actions: the op selects the production step; the arguments come from the row ----

	act_init :: proc(s: ^Sut, row: q.Row) -> bool {
		st, is_rec := row["st"].(json.Object)
		if !is_rec {
			fmt.eprintfln("SCHEMA init row has no st record")
			return false
		}
		ph, ok_ph := q.integer(st["ph"])
		ehi, ok_hi := q.integer(st["ehi"])
		elo, ok_lo := q.integer(st["elo"])
		starts, ok_st := q.integer(st["starts"])
		if !(ok_ph && ok_hi && ok_lo && ok_st) {
			fmt.eprintfln("SCHEMA init row: ph, ehi, elo or starts is not an exact integer")
			return false
		}
		fixture := -1
		if ph == 0 && ehi == 0 && elo == 0 && starts == 0 {
			fixture = 0
		} else if ph == 0 && ehi == 4294967295 && elo == 4294967294 {
			fixture = 1
		}
		if fixture < 0 {
			fmt.eprintfln("SCHEMA unknown initial state (ph=%d ehi=%d elo=%d starts=%d)", ph, ehi, elo, starts)
			return false
		}
		destroy(s)
		s.h = new(win.Resident_Harness)
		if !win.resident_test_reset(s.h, fixture) {
			fmt.eprintfln("REFUSED fixture %d", fixture)
			return false
		}
		s.op = "init"
		s.arg = 0
		s.stutter = false
		s.obs = win.resident_test_observe(s.h)
		g_row = 0
		return true
	}

	act_step :: proc(s: ^Sut, row: q.Row) -> bool {
		if s.h == nil || !s.h.ready {
			fmt.eprintfln("SCHEMA operation before init")
			return false
		}
		op, is_str := row["op"].(string)
		arg, ok := q.integer(row["arg"])
		if !is_str || !ok || arg < 0 || arg > 1000 {
			fmt.eprintfln("SCHEMA row %d: bad op or argument", g_row + 1)
			return false
		}
		s.op = op
		s.arg = arg
		s.stutter = false
		if !win.resident_test_step(s.h, op, int(arg)) {
			fmt.eprintfln("REFUSED stimulus op=%s arg=%d at row %d of %s", op, arg, g_row + 1, g_trace)
			return false
		}
		s.obs = win.resident_test_observe(s.h)
		g_row += 1
		g_rows += 1
		emit(g_trace, g_row, op, arg, s.obs)
		return true
	}

	// A stutter is not a production step: production state is only observed again.
	act_stutter :: proc(s: ^Sut, row: q.Row) -> bool {
		if s.h == nil || !s.h.ready {
			fmt.eprintfln("SCHEMA operation before init")
			return false
		}
		s.op = "stutter"
		s.arg = 0
		s.stutter = true
		s.obs = win.resident_test_observe(s.h)
		return true
	}

	// Decodes the expected row exactly and strictly: every field of st and pv must be present, an
	// exact integer, and nothing else may be in the records.
	expected_columns :: proc(row: q.Row, out: ^[N_COLS]i64) -> bool {
		st, ok_st := row["st"].(json.Object)
		pv, ok_pv := row["pv"].(json.Object)
		if !ok_st || !ok_pv {
			fmt.eprintfln("SCHEMA row %d of %s: st or pv is not a record", g_row, g_trace)
			return false
		}
		if len(st) != N_STATE || len(pv) != N_STATE {
			fmt.eprintfln("SCHEMA row %d of %s: st has %d fields and pv %d, expected %d", g_row, g_trace, len(st), len(pv), N_STATE)
			return false
		}
		for key, i in ST_KEYS {
			v, ok := q.integer(st[key])
			if !ok {
				fmt.eprintfln("SCHEMA row %d of %s: st.%s is missing or not an exact integer", g_row, g_trace, key)
				return false
			}
			out[i] = v
		}
		for key, i in PREV_KEYS {
			v, ok := q.integer(pv[key])
			if !ok {
				fmt.eprintfln("SCHEMA row %d of %s: pv.%s is missing or not an exact integer", g_row, g_trace, key)
				return false
			}
			out[N_STATE + 1 + i] = v
		}
		fx, ok_fx := q.integer(row["fx"])
		if !ok_fx {
			fmt.eprintfln("SCHEMA row %d of %s: fx is missing or not an exact integer", g_row, g_trace)
			return false
		}
		out[N_STATE] = fx
		return true
	}

	// Every column, on every row including init. For a stutter only the state columns are
	// observed again; the effect must be zero and the previous record must equal the state.
	matches :: proc(s: ^Sut, row: q.Row) -> bool {
		want: [N_COLS]i64
		if !expected_columns(row, &want) {
			return false
		}
		got := columns(s.obs)
		ok := true
		last := N_COLS
		if s.stutter {
			last = N_STATE
			if want[N_STATE] != 0 {
				fmt.eprintfln("MISMATCH trace=%s row=%d op=stutter field=fx expected=%d actual=0", g_trace, g_row, want[N_STATE])
				ok = false
			}
			for key, i in PREV_KEYS {
				for name, j in ST_KEYS {
					if name == key && want[N_STATE + 1 + i] != want[j] {
						fmt.eprintfln("MISMATCH trace=%s row=%d op=stutter field=%s expected=%d actual=%d", g_trace, g_row, PREV_NAMES[i], want[j], want[N_STATE + 1 + i])
						ok = false
					}
				}
			}
		}
		for i in 0 ..< last {
			if got[i] != want[i] {
				fmt.eprintfln("MISMATCH trace=%s row=%d op=%s arg=%d field=%s expected=%d actual=%d", g_trace, g_row, s.op, s.arg, column_name(i), want[i], got[i])
				ok = false
			}
		}
		return ok
	}

	OPS := [?]string {
		"turn_wait", "turn_open", "turn_close", "turn_quit", "begin", "acquire", "init_enter", "go_live", "req_close",
		"native_close", "submit", "finish", "detach", "drain_timeout", "retire", "cleanup", "ended_reply", "enter_cb",
		"leave_cb",
	}

	make_model :: proc() -> q.Model(Sut) {
		actions := make(map[string]proc(state: ^Sut, row: q.Row) -> bool)
		actions["init"] = act_init
		actions["stutter"] = act_stutter
		for name in OPS {
			actions[name] = act_step
		}
		return q.Model(Sut){selector = "op", actions = actions, matches = matches}
	}

	replay_all :: proc() -> bool {
		model := make_model()
		defer delete(model.actions)
		for path in g_paths {
			g_trace = trace_name(path)
			g_traces += 1
			s: Sut
			ok := q.replay(model, &s, path)
			destroy(&s) // unwind even a truncated trace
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
		testing.expect(t, false, "built without -define:WINDOW_RESIDENT_TEST_HOOKS=true")
	} else {
		if len(g_paths) == 0 {
			fmt.eprintfln("usage: <replay runner> TRACE.itf.json... (original Quint ITF files; no options)")
			testing.expect(t, false, "no trace given")
			return
		}
		for p in g_paths {
			if strings.has_prefix(p, "-") {
				fmt.eprintfln("unknown option %s", p)
				fmt.eprintfln("usage: <replay runner> TRACE.itf.json... (original Quint ITF files; no options)")
				testing.expect(t, false, "unknown option")
				return
			}
		}
		if !testing.expect(t, replay_all(), "replay failed") {
			return
		}
		fmt.printfln("REPLAYED traces=%d rows=%d", g_traces, g_rows)
	}
}
