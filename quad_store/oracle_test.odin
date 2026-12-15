#+build darwin
#+test
#+vet !unused-imports
package gekko_quad_store

// Compares the private production helpers with the rows Lean evaluates from the audited
// quad_store/Bounds.lean. check.py writes the input manifest (QUAD_STORE_CASES: `id kind ints...`,
// one case per line, ids contiguous from zero), runs the Lean driver on it, validates its strict
// JSON Lines and publishes the file as QUAD_STORE_ORACLE. This file runs the production helpers
// that prepare, upload, validate_range and encode call on the SAME inputs independently, compares
// each canonical result line with the oracle line of the same id byte for byte, and writes its
// actual lines to QUAD_STORE_ACTUALS/<test>.jsonl for check.py's own strict comparison. An unset
// variable, unreadable file, bad count, missing, unexpected or divergent row fails. The numbers
// are integers only: no giant allocation and no native call happens here.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

Cases :: struct {
	lines:  []string, // one manifest line per id
	oracle: []string, // one oracle line per id, then the terminal row
	data:   [2][]byte,
}

env_path :: proc(t: ^testing.T, name: string) -> (string, bool) {
	path := os.get_env_alloc(name, context.allocator)
	if !testing.expectf(t, len(path) > 0 && strings.has_prefix(path, "/"), "%s is not set to an absolute path", name) {
		delete(path)
		return "", false
	}
	return path, true
}

cases_load :: proc(t: ^testing.T, c: ^Cases) -> bool {
	cpath := env_path(t, "QUAD_STORE_CASES") or_return
	defer delete(cpath)
	opath := env_path(t, "QUAD_STORE_ORACLE") or_return
	defer delete(opath)
	cdata, cerr := os.read_entire_file(cpath, context.allocator)
	if !testing.expectf(t, cerr == nil && len(cdata) > 0, "cases unreadable or empty: %v", cerr) {
		return false
	}
	odata, oerr := os.read_entire_file(opath, context.allocator)
	if !testing.expectf(t, oerr == nil && len(odata) > 0, "oracle unreadable or empty: %v", oerr) {
		delete(cdata)
		return false
	}
	c.data = {cdata, odata}
	c.lines = split_nonempty(string(cdata))
	c.oracle = split_nonempty(string(odata))
	n := len(c.lines)
	if !testing.expectf(t, n > 0 && len(c.oracle) == n + 1, "oracle has %d lines for %d cases", len(c.oracle), n) {
		return false
	}
	terminal := fmt.aprintf("{{\"v\":1,\"end\":true,\"count\":%d}}", n)
	defer delete(terminal)
	return testing.expectf(t, c.oracle[n] == terminal, "terminal row %q, want %q", c.oracle[n], terminal)
}

cases_free :: proc(c: ^Cases) {
	delete(c.lines)
	delete(c.oracle)
	delete(c.data[0])
	delete(c.data[1])
	c^ = {}
}

split_nonempty :: proc(text: string) -> []string {
	out: [dynamic]string
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if len(strings.trim_space(line)) > 0 {
			append(&out, line)
		}
	}
	return out[:]
}

// Case is one parsed manifest line.
Case :: struct {
	id:     int,
	kind:   string,
	fields: [dynamic]i64,
	big:    u64, // the last field read as unsigned (the raw device limit of a clamp row)
}

case_parse :: proc(t: ^testing.T, line: string, index: int, cs: ^Case) -> bool {
	parts := strings.fields(line)
	defer delete(parts)
	if !testing.expectf(t, len(parts) >= 2, "malformed manifest row %q", line) {
		return false
	}
	id, ok := strconv.parse_int(parts[0], 10)
	if !testing.expectf(t, ok && id == index, "manifest id %q at index %d", parts[0], index) {
		return false
	}
	cs.id, cs.kind = id, parts[1]
	for p in parts[2:] {
		if len(p) > 0 && p[0] != '-' {
			if u, uok := strconv.parse_u64(p, 10); uok {
				cs.big = u
			}
		}
		v, vok := strconv.parse_i64(p, 10)
		if !vok {
			v = max(i64) // an unsigned value above i64: only the clamp row may carry it
		}
		append(&cs.fields, v)
	}
	return true
}

row_prefix :: proc(id: int, kind, body: string) -> string {
	return fmt.aprintf("{{\"v\":1,\"id\":%d,\"kind\":\"%s\",%s}}", id, kind, body)
}

// write_actuals publishes the actual rows of one test for check.py's strict comparison.
write_actuals :: proc(t: ^testing.T, name: string, rows: []string) {
	dir, ok := env_path(t, "QUAD_STORE_ACTUALS")
	if !ok {
		return
	}
	defer delete(dir)
	b: strings.Builder
	defer strings.builder_destroy(&b)
	for r in rows {
		strings.write_string(&b, r)
		strings.write_byte(&b, '\n')
	}
	path := fmt.aprintf("%s/%s.jsonl", dir, name)
	defer delete(path)
	err := os.write_entire_file(path, transmute([]byte)strings.to_string(b))
	testing.expectf(t, err == nil, "cannot write actuals %s: %v", path, err)
}

free_rows :: proc(rows: ^[dynamic]string) {
	for r in rows {
		delete(r)
	}
	delete(rows^)
}

Handler :: proc(t: ^testing.T, cs: ^Case) -> (body: string, ok: bool)

// run_kind runs every manifest case of one kind through `handle`, compares with the oracle line
// of the same id and publishes the actuals. At least one case must exist.
run_kind :: proc(t: ^testing.T, kind: string, handle: Handler) {
	c: Cases
	if !cases_load(t, &c) {
		cases_free(&c)
		return
	}
	defer cases_free(&c)
	rows: [dynamic]string
	defer free_rows(&rows)
	for line, i in c.lines {
		cs: Case
		defer delete(cs.fields)
		if !case_parse(t, line, i, &cs) {
			return
		}
		if cs.kind != kind {
			continue
		}
		body, ok := handle(t, &cs)
		if !ok {
			return
		}
		row := row_prefix(cs.id, cs.kind, body)
		delete(body)
		append(&rows, row)
		testing.expectf(t, row == c.oracle[i], "oracle mismatch id=%d lean=%q odin=%q", cs.id, c.oracle[i], row)
	}
	testing.expectf(t, len(rows) > 0, "%s: the manifest has no such cases", kind)
	write_actuals(t, kind, rows[:])
}

want_fields :: proc(t: ^testing.T, cs: ^Case, n: int) -> bool {
	return testing.expectf(t, len(cs.fields) == n, "id %d kind %s: %d fields, want %d", cs.id, cs.kind, len(cs.fields), n)
}

handle_dbl :: proc(t: ^testing.T, cs: ^Case) -> (string, bool) {
	if !want_fields(t, cs, 1) {
		return "", false
	}
	return fmt.aprintf("\"val\":%d", sat_double(int(cs.fields[0]))), true
}

handle_clamp :: proc(t: ^testing.T, cs: ^Case) -> (string, bool) {
	if !want_fields(t, cs, 1) {
		return "", false
	}
	return fmt.aprintf("\"val\":%d", clamp_limit(uint(cs.big))), true
}

handle_size :: proc(t: ^testing.T, cs: ^Case) -> (string, bool) {
	if !want_fields(t, cs, 2) {
		return "", false
	}
	bytes, e := size_check(int(cs.fields[0]), int(cs.fields[1]))
	return fmt.aprintf("\"err\":%d,\"bytes\":%d", int(e), bytes), true
}

handle_grow :: proc(t: ^testing.T, cs: ^Case) -> (string, bool) {
	if !want_fields(t, cs, 3) {
		return "", false
	}
	f := cs.fields
	want, bytes, e := grow_plan(int(f[0]), int(f[1]), int(f[2]))
	return fmt.aprintf("\"err\":%d,\"want\":%d,\"bytes\":%d", int(e), want, bytes), true
}

handle_range :: proc(t: ^testing.T, cs: ^Case) -> (string, bool) {
	if !want_fields(t, cs, 6) {
		return "", false
	}
	f := cs.fields
	offset, span, e := range_plan(int(f[0]), int(f[1]), int(f[2]), int(f[3]), int(f[4]), f[5] != 0)
	return fmt.aprintf("\"err\":%d,\"offset\":%d,\"span\":%d", int(e), offset, span), true
}

handle_box :: proc(t: ^testing.T, cs: ^Case) -> (string, bool) {
	if !want_fields(t, cs, 6) {
		return "", false
	}
	f := cs.fields
	ok := box_ok(int(f[0]), int(f[1]), int(f[2]), int(f[3]), int(f[4]), int(f[5]))
	return fmt.aprintf("\"ok\":%d", 1 if ok else 0), true
}

// One upload transition per entry through the production plan: the capacity becomes the planned
// size and live the record count on success; on any error the capacity stays and live is zero.
handle_chain :: proc(t: ^testing.T, cs: ^Case) -> (string, bool) {
	if !testing.expectf(t, len(cs.fields) >= 2, "id %d: chain without steps", cs.id) {
		return "", false
	}
	limit := int(cs.fields[0])
	capacity := 0
	b: strings.Builder
	defer strings.builder_destroy(&b)
	for n, i in cs.fields[1:] {
		plan := upload_plan(capacity, limit, int(n))
		live := 0
		if plan.e == .None {
			capacity = plan.want
			live = int(n)
		}
		if i > 0 {
			strings.write_string(&b, ",")
		}
		fmt.sbprintf(&b, "[%d,%d,%d]", int(plan.e), capacity, live)
	}
	return fmt.aprintf("\"steps\":[%s]", strings.to_string(b)), true
}

@(test)
oracle_sat_double_and_clamp :: proc(t: ^testing.T) {
	run_kind(t, "dbl", handle_dbl)
	run_kind(t, "clamp", handle_clamp)
}

@(test)
oracle_size :: proc(t: ^testing.T) {
	run_kind(t, "size", handle_size)
}

@(test)
oracle_grow :: proc(t: ^testing.T) {
	run_kind(t, "grow", handle_grow)
}

@(test)
oracle_range :: proc(t: ^testing.T) {
	run_kind(t, "range", handle_range)
}

@(test)
oracle_box :: proc(t: ^testing.T) {
	run_kind(t, "box", handle_box)
}

@(test)
oracle_transition_chains :: proc(t: ^testing.T) {
	run_kind(t, "chain", handle_chain)
}
