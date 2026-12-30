#+feature dynamic-literals
package main

// Replay driver of the dialogs completion machine. Both modes call only the PRODUCTION
// transitions of dialogs/state; nothing is restored or repaired from expected values.
//
//   replay vectors CORPUS     prints one keyed line per corpus step (compared with Lean)
//   replay itf TRACE...       replays Quint ITF traces and compares every column per step
//
// Exit codes: 0 ok, 1 replay failure, 2 usage, 3 memory error.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import st "../../../dialogs/state"

OPS :: [5]string{"admit", "finish", "native", "take", "release"}

Sut :: struct {
	m:                     st.Machine,
	code, tres, tidx, thp: i64,
	unch:                  i64,
}

g_steps: int
g_traces: int
g_pairs: [5][4]int // operation x code (0..3; finish/take/others use 0 and 1)

fresh :: proc() -> st.Machine {
	return st.Machine{result = .Unavailable, index = -1}
}

tok_of :: proc(m: ^st.Machine, mode: i64) -> (u64, bool) {
	switch mode {
	case 0:
		return m.token, true
	case 1:
		return m.token - 1 if m.token > 0 else 0, true
	case 2:
		return m.token + 1, true
	}
	return 0, false
}

in_range :: proc(v, lo, hi: i64) -> bool {
	return v >= lo && v <= hi
}

// One production transition. Returns false for an out-of-domain stimulus.
apply :: proc(s: ^Sut, op: string, a, b, c, d: i64) -> bool {
	before := s.m
	s.code, s.tres, s.tidx, s.thp = 0, -1, -1, 0
	m := &s.m
	switch op {
	case "admit":
		if !in_range(a, 0, 1) || !in_range(b, 0, 1) || !in_range(c, 0, 1) || !in_range(d, 0, 5) {
			return false
		}
		res, _ := st.admit(m, a != 0, b != 0, st.Kind(c), int(d))
		s.code = i64(res)
	case "finish":
		tok, ok := tok_of(m, a)
		if !ok || !in_range(b, 0, 4) || !in_range(c, -1, 3) || !in_range(d, 0, 1) {
			return false
		}
		s.code = 1 if st.finish(m, tok, st.Outcome(b), int(c), d != 0) else 0
	case "native":
		tok, ok := tok_of(m, a)
		if !ok || !in_range(b, -1, 5) {
			return false
		}
		o, idx := st.choice_outcome(m.count, int(b))
		s.code = 1 if st.finish(m, tok, o, idx, false) else 0
	case "take":
		tok, ok := tok_of(m, a)
		if !ok {
			return false
		}
		o, idx, hp, took := st.take(m, tok)
		s.code, s.tres, s.tidx, s.thp = 1 if took else 0, i64(o), i64(idx), 1 if hp else 0
	case "release":
		tok, ok := tok_of(m, a)
		if !ok {
			return false
		}
		st.release(m, tok)
	case:
		return false
	}
	s.unch = 1 if s.m == before else 0
	for name, i in OPS {
		if name == op && s.code >= 0 && s.code < 4 {
			g_pairs[i][s.code] += 1
		}
	}
	g_steps += 1
	return true
}

// ---- corpus mode ----------------------------------------------------------------------------

columns :: proc(s: ^Sut) -> string {
	m := &s.m
	return fmt.tprintf("%d %d %d %d %d %d %d", int(m.phase), int(m.result), m.index, 1 if m.has_path else 0, m.admitted, m.completed, int(m.token))
}

vectors :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("cannot read", path)
		return 1
	}
	defer delete(data)
	s: Sut
	name := ""
	n := 0
	rows := 0
	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) == 0 || strings.has_prefix(f[0], "#") {
			continue
		}
		if f[0] == "T" && len(f) == 2 {
			name, n = f[1], 0
			s = Sut{m = fresh()}
			g_traces += 1
			continue
		}
		if len(f) != 5 || name == "" {
			fmt.eprintln("malformed corpus line:", line)
			return 1
		}
		args: [4]i64
		for i in 0 ..< 4 {
			v, ok := strconv.parse_i64(f[i + 1], 10)
			if !ok {
				fmt.eprintln("malformed integer:", line)
				return 1
			}
			args[i] = v
		}
		n += 1
		if !apply(&s, f[0], args[0], args[1], args[2], args[3]) {
			fmt.eprintln("stimulus outside the domain:", line)
			return 1
		}
		rows += 1
		fmt.printfln("V %s %d %s %d %d %d %d | %d %d %d %d | %s", name, n, f[0], args[0], args[1], args[2], args[3], s.code, s.tres, s.tidx, s.thp, columns(&s))
		free_all(context.temp_allocator)
	}
	if rows == 0 {
		fmt.eprintln("empty corpus")
		return 1
	}
	return 0
}

// ---- ITF mode ----------------------------------------------------------------------------------

arg :: proc(row: q.Row, key: string) -> (i64, bool) {
	return q.integer(row[key])
}

run_row :: proc(s: ^Sut, op: string, row: q.Row) -> bool {
	a, ok1 := arg(row, "a")
	b, ok2 := arg(row, "b")
	c, ok3 := arg(row, "c")
	d, ok4 := arg(row, "d")
	if !(ok1 && ok2 && ok3 && ok4) {
		fmt.eprintln("  malformed arguments")
		return false
	}
	return apply(s, op, a, b, c, d)
}

act_init :: proc(s: ^Sut, row: q.Row) -> bool {
	s^ = Sut{m = fresh(), tres = -1, tidx = -1, unch = 1}
	return true
}
act_admit :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "admit", row)}
act_finish :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "finish", row)}
act_native :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "native", row)}
act_take :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "take", row)}
act_release :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "release", row)}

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

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	ok := true
	m := &s.m
	cmp_int(&ok, row, "ph", i64(m.phase))
	cmp_int(&ok, row, "kd", i64(m.kind))
	cmp_int(&ok, row, "cnt", i64(m.count))
	cmp_int(&ok, row, "tok", i64(m.token))
	cmp_int(&ok, row, "adm", i64(m.admitted))
	cmp_int(&ok, row, "cmp", i64(m.completed))
	cmp_int(&ok, row, "res", i64(m.result))
	cmp_int(&ok, row, "idx", i64(m.index))
	cmp_int(&ok, row, "hp", 1 if m.has_path else 0)
	cmp_int(&ok, row, "code", s.code)
	cmp_int(&ok, row, "tres", s.tres)
	cmp_int(&ok, row, "tidx", s.tidx)
	cmp_int(&ok, row, "thp", s.thp)
	cmp_int(&ok, row, "unch", s.unch)
	return ok
}

itf :: proc(paths: []string) -> int {
	model := q.Model(Sut) {
		selector = "op",
		actions = {"init" = act_init, "admit" = act_admit, "finish" = act_finish, "native" = act_native, "take" = act_take, "release" = act_release},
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
	word := os.args[1] if len(os.args) > 1 else ""
	named := word == "vectors" || word == "itf"
	if len(os.args) < 2 || (named && len(os.args) < 3) {
		fmt.eprintfln("usage: %s vectors CORPUS | [itf] TRACE...", os.args[0])
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	code := vectors(os.args[2]) if word == "vectors" else itf(os.args[2 if named else 1:])
	if code == 0 {
		parts: strings.Builder
		strings.builder_init(&parts)
		for name, i in OPS {
			for c in 0 ..< 4 {
				fmt.sbprintf(&parts, "%s:%d=%d;", name, c, g_pairs[i][c])
			}
		}
		fmt.printfln("REPLAY traces=%d steps=%d", g_traces, g_steps)
		fmt.printfln("PAIRS %s", strings.to_string(parts))
		strings.builder_destroy(&parts)
	}
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
