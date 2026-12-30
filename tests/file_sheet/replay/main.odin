#+feature dynamic-literals
package main

// Replay driver of the file sheet lifecycle. Both modes call only the PRODUCTION state
// procedures of dialogs/file_sheet/state, in the order the production host calls them;
// nothing is restored or repaired from expected values. Two parents (101, 202, 303 by code)
// share a table limited to two records.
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
import st "../../../dialogs/file_sheet/state"

OPS :: [5]string{"begin", "complete", "poll", "cancel", "close"}
@(rodata)
OWNERS := [4]int{0, 101, 202, 303}

// The pin state the host holds between claim, publish and unpin; ITF only, not in the vectors.
Held :: struct {
	pins, claimed: [2]i64,
}

Proj :: struct {
	slot: [2][7]i64, // ph st ln ob sh id ow
	glob: [5]i64, // last accS relS accO relO
}

Sut :: struct {
	t:    st.Table,
	h:    [3]u64, // the handle last returned for each parent; kept after consumption (stale)
	code: i64,
	aux:  i64,
	unch: i64,
}

g_steps: int
g_traces: int
g_pairs: [5][6]int // operation x code (0..5)

fresh :: proc() -> Sut {
	s: Sut
	st.init(&s.t, 2)
	s.unch = 1
	return s
}

owner_code :: proc(owner: int) -> i64 {
	for o, i in OWNERS {
		if o == owner {
			return i64(i)
		}
	}
	return -1
}

proj :: proc(t: ^st.Table) -> Proj {
	p: Proj
	for i in 0 ..< 2 {
		r := &t.rec[i]
		p.slot[i] = {
			i64(r.phase),
			i64(r.status),
			i64(r.len),
			1 if .Observer in r.live else 0,
			1 if .Sheet in r.live else 0,
			i64(r.id),
			owner_code(r.owner),
		}
	}
	p.glob = {i64(t.last), i64(t.acquired[.Sheet]), i64(t.released[.Sheet]), i64(t.acquired[.Observer]), i64(t.released[.Observer])}
	return p
}

tok_of :: proc(s: ^Sut, mode: i64) -> (u64, bool) {
	switch mode {
	case 0, 1, 2:
		return s.h[mode], true
	case 3:
		return s.t.last + 1, true
	case 4:
		return 0, true
	}
	return 0, false
}

in_range :: proc(v, lo, hi: i64) -> bool {
	return v >= lo && v <= hi
}

held :: proc(t: ^st.Table) -> Held {
	h: Held
	for i in 0 ..< 2 {
		h.pins[i] = i64(t.rec[i].pins)
		h.claimed[i] = 1 if t.rec[i].claimed else 0
	}
	return h
}

// The begin tail of the host for each mode (0 normal, 1 inline completion, 2 failure before the
// sheet start, 3 parent closed during setup), with the same primitives in the same order.
begin_op :: proc(s: ^Sut, o, valid, main, mode: i64) {
	owner := OWNERS[o]
	a, slot, id := st.reserve(&s.t, main != 0, valid != 0, owner)
	s.code = i64(a)
	if a != .Admitted {
		return
	}
	st.acquire(&s.t, slot, id, .Observer)
	st.acquire(&s.t, slot, id, .Sheet)
	switch mode {
	case 0:
		st.begin_sent(&s.t, slot, id)
		s.aux = i64(st.started(&s.t, slot, id)) + 1
		st.unpin(&s.t, slot)
	case 1:
		st.begin_sent(&s.t, slot, id)
		src := [5]u8{'/', 'a', 'b', 'c', 'd'}
		if cs, ok := st.claim(&s.t, id); ok {
			st.publish(&s.t, cs, id, .Chosen, src[:])
			st.unpin(&s.t, cs)
		}
		s.aux = i64(st.started(&s.t, slot, id)) + 1
		st.unpin(&s.t, slot)
	case 2:
		st.revoke(&s.t, id)
		s.aux = 0
		st.unpin(&s.t, slot)
	case 3:
		st.begin_sent(&s.t, slot, id)
		st.revoke(&s.t, id) // the parent closes inside the sheet start
		s.aux = i64(st.started(&s.t, slot, id)) + 1
		st.revoke(&s.t, id) // the host's rollback finds it already revoked
		st.unpin(&s.t, slot)
	}
	if mode < 2 {
		s.h[o - 1] = id
	}
}

// One production transition. Returns false for an out-of-domain stimulus.
apply :: proc(s: ^Sut, op: string, a, b, c, d: i64) -> bool {
	before, before_held := proj(&s.t), held(&s.t)
	s.code, s.aux = 0, 0
	switch op {
	case "begin":
		if !in_range(a, 0, 3) || !in_range(b, 0, 1) || !in_range(c, 0, 1) || !in_range(d, 0, 3) {
			return false
		}
		begin_op(s, a, b, c, d)
	case "complete":
		tok, ok := tok_of(s, a)
		if !ok || !in_range(b, 1, 3) || !in_range(c, 0, 4096) {
			return false
		}
		if slot, claimed := st.claim(&s.t, tok); claimed {
			bytes: [st.MAX_PATH]u8
			for i in 0 ..< len(bytes) {
				bytes[i] = 'x'
			}
			st.publish(&s.t, slot, tok, st.Status(b), bytes[:c])
			st.unpin(&s.t, slot)
			s.code = 1
		}
		s.aux = s.code
	case "poll":
		tok, ok := tok_of(s, a)
		if !ok || !in_range(b, 0, 4096) {
			return false
		}
		r, n, slot := st.poll(&s.t, tok, int(b))
		s.code, s.aux = i64(r), i64(n)
		if r != .Pending && slot >= 0 {
			st.settle(&s.t, slot)
		}
	case "cancel":
		tok, ok := tok_of(s, a)
		if !ok {
			return false
		}
		rv := st.revoke(&s.t, tok)
		if rv.found {
			s.code = 1
			s.aux = 1 if rv.end_sheet else 0
			st.settle(&s.t, st.find(&s.t, tok))
		}
	case "close":
		if !in_range(a, 0, 3) {
			return false
		}
		rv, slot := st.close_owner(&s.t, OWNERS[a])
		if rv.found {
			s.code = 1
			s.aux = 1 if rv.end_sheet else 0
			st.settle(&s.t, slot)
		}
	case "claim":
		tok, ok := tok_of(s, a)
		if !ok {
			return false
		}
		if _, claimed := st.claim(&s.t, tok); claimed {
			s.code = 1
		}
	case "publish":
		tok, ok := tok_of(s, a)
		if !ok || !in_range(b, 1, 3) || !in_range(c, 0, 4096) {
			return false
		}
		// a pinned record keeps its id, so this is the slot the claim returned
		if slot := st.find(&s.t, tok); slot >= 0 {
			bytes: [st.MAX_PATH]u8
			for i in 0 ..< len(bytes) {
				bytes[i] = 'x'
			}
			if st.publish(&s.t, slot, tok, st.Status(b), bytes[:c]) {
				s.code = 1
			}
		}
	case "unpin":
		tok, ok := tok_of(s, a)
		if !ok {
			return false
		}
		if slot := st.find(&s.t, tok); slot >= 0 && s.t.rec[slot].pins > 0 {
			st.unpin(&s.t, slot)
			s.code = 1
		}
	case:
		return false
	}
	s.unch = 1 if proj(&s.t) == before && held(&s.t) == before_held else 0
	for name, i in OPS {
		if name == op && s.code >= 0 && s.code < 6 {
			g_pairs[i][s.code] += 1
		}
	}
	g_steps += 1
	return true
}

// ---- corpus mode ----------------------------------------------------------------------------

columns :: proc(s: ^Sut) -> string {
	p := proj(&s.t)
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	for sl in p.slot {
		for v in sl {
			fmt.sbprintf(&b, "%d ", v)
		}
	}
	for v in p.glob {
		fmt.sbprintf(&b, "%d ", v)
	}
	fmt.sbprintf(&b, "%d %d %d", s.h[0], s.h[1], s.h[2])
	return strings.to_string(b)
}

vectors :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("cannot read", path)
		return 1
	}
	defer delete(data)
	s := new(Sut)
	defer free(s)
	s^ = fresh()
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
			s^ = fresh()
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
		if !apply(s, f[0], args[0], args[1], args[2], args[3]) {
			fmt.eprintln("stimulus outside the domain:", line)
			return 1
		}
		rows += 1
		fmt.printfln("V %s %d %s %d %d %d %d | %d %d %d | %s", name, n, f[0], args[0], args[1], args[2], args[3], s.code, s.aux, s.unch, columns(s))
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
	s^ = fresh()
	return true
}
act_begin :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "begin", row)}
act_complete :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "complete", row)}
act_poll :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "poll", row)}
act_cancel :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "cancel", row)}
act_close :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "close", row)}
act_claim :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "claim", row)}
act_publish :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "publish", row)}
act_unpin :: proc(s: ^Sut, row: q.Row) -> bool {return run_row(s, "unpin", row)}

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

SLOT_KEYS :: [7]string{"ph", "st", "ln", "ob", "sh", "id", "ow"}
GLOB_KEYS :: [5]string{"last", "accS", "relS", "accO", "relO"}

matches :: proc(s: ^Sut, row: q.Row) -> bool {
	ok := true
	p := proj(&s.t)
	for k, j in SLOT_KEYS {
		cmp_int(&ok, row, fmt.tprintf("%s0", k), p.slot[0][j])
		cmp_int(&ok, row, fmt.tprintf("%s1", k), p.slot[1][j])
	}
	h := held(&s.t)
	cmp_int(&ok, row, "pins0", h.pins[0])
	cmp_int(&ok, row, "pins1", h.pins[1])
	cmp_int(&ok, row, "cl0", h.claimed[0])
	cmp_int(&ok, row, "cl1", h.claimed[1])
	for k, j in GLOB_KEYS {
		cmp_int(&ok, row, k, p.glob[j])
	}
	cmp_int(&ok, row, "h1", i64(s.h[0]))
	cmp_int(&ok, row, "h2", i64(s.h[1]))
	cmp_int(&ok, row, "h3", i64(s.h[2]))
	cmp_int(&ok, row, "code", s.code)
	cmp_int(&ok, row, "aux", s.aux)
	cmp_int(&ok, row, "unch", s.unch)
	free_all(context.temp_allocator)
	return ok
}

itf :: proc(paths: []string) -> int {
	model := q.Model(Sut) {
		selector = "op",
		actions = {"init" = act_init, "begin" = act_begin, "complete" = act_complete, "poll" = act_poll, "cancel" = act_cancel, "close" = act_close, "claim" = act_claim, "publish" = act_publish, "unpin" = act_unpin},
		matches = matches,
	}
	defer delete(model.actions)
	s := new(Sut)
	defer free(s)
	for path in paths {
		before := g_steps
		ok := q.replay(model, s, path)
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
			for c in 0 ..< 6 {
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
