#+test
package layout

// Compares the public `update` with the rows Lean evaluates from the audited layout/Layout.lean.
// check.py writes the manifest (LAYOUT_CASES: `id kind ints...`, one case per line, ids
// contiguous from zero, lengths in ticks), runs the Lean driver on it, validates its strict JSON
// Lines and publishes the file as LAYOUT_ORACLE. This test feeds ONLY the manifest inputs to the
// public update (reconstructing line numbers, origins and growth shares from the actual results,
// never from private helpers), compares each canonical row byte for byte with the oracle row of
// the same id, and writes its actual rows to LAYOUT_ACTUALS/oracle.jsonl for check.py's own
// strict comparison. An unset variable, unreadable file, bad count, missing or divergent row
// fails.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

env_path :: proc(tt: ^testing.T, name: string) -> (string, bool) {
	path := os.get_env_alloc(name, context.allocator)
	if !testing.expectf(tt, len(path) > 0 && strings.has_prefix(path, "/"), "%s is not set to an absolute path", name) {
		delete(path)
		return "", false
	}
	return path, true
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

parse_fields :: proc(line: string) -> (fields: []i64, kind: string, ok: bool) {
	words := strings.fields(line)
	defer delete(words)
	if len(words) < 2 {
		return nil, "", false
	}
	out := make([]i64, len(words) - 2)
	for w, i in words[2:] {
		v, parsed := strconv.parse_i64(w)
		if !parsed {
			delete(out)
			return nil, "", false
		}
		out[i] = v
	}
	id, id_ok := strconv.parse_i64(words[0])
	if !id_ok {
		delete(out)
		return nil, "", false
	}
	// the id travels as the first field of the returned slice for the caller
	all := make([]i64, len(out) + 1)
	all[0] = id
	copy(all[1:], out)
	delete(out)
	return all, strings.clone(words[1]), true
}

ticks_to_points :: proc(t: i64) -> f64 {
	return f64(t) / TICK
}

write_ints :: proc(b: ^strings.Builder, xs: []i64) {
	strings.write_byte(b, '[')
	for x, i in xs {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		fmt.sbprintf(b, "%d", x)
	}
	strings.write_byte(b, ']')
}

oracle_case :: proc(tt: ^testing.T, e: ^Env, line: string) -> string {
	fields, kind, ok := parse_fields(line)
	if !testing.expectf(tt, ok, "malformed manifest row %q", line) {
		return ""
	}
	defer delete(fields)
	defer delete(kind)
	id := fields[0]
	args := fields[1:]
	b: strings.Builder
	strings.write_string(&b, "{\"v\":1,\"id\":")
	fmt.sbprintf(&b, "%d,\"kind\":\"%s\",", id, kind)
	switch kind {
	case "fit":
		wrap, gap, inner, n := args[0], args[1], args[2], int(args[3])
		bases := args[4:]
		nodes := make([]Node, n + 1)
		defer delete(nodes)
		nodes[0] = root_node(.Row)
		nodes[0].wrap = wrap != 0
		nodes[0].gap = ticks_to_points(gap)
		for i in 0 ..< n {
			nodes[i + 1] = leaf_node(0, ticks_to_points(bases[i]), 1)
		}
		d := run(e, nodes, vp_of(ticks_to_points(inner), 10))
		testing.expectf(tt, d.code == .None, "fit %d: %v", id, d)
		lines := make([]i64, n)
		xs := make([]i64, n)
		defer delete(lines)
		defer delete(xs)
		if d.code == .None {
			r := view(e.pub)
			for i in 0 ..< n {
				lines[i] = i64(r[i + 1].line)
				xs[i] = r[i + 1].logical.left
			}
		}
		strings.write_string(&b, "\"lines\":")
		write_ints(&b, lines)
		strings.write_string(&b, ",\"x\":")
		write_ints(&b, xs)
	case "grow":
		gap, inner, n := args[0], args[1], int(args[2])
		nodes := make([]Node, n + 1)
		defer delete(nodes)
		nodes[0] = root_node(.Row)
		nodes[0].gap = ticks_to_points(gap)
		for i in 0 ..< n {
			base, cap, weight := args[3 + 3 * i], args[4 + 3 * i], args[5 + 3 * i]
			lf := leaf_node(0, ticks_to_points(base), 1)
			lf.grow = int(weight)
			lf.x.has_max = true
			lf.x.max = ticks_to_points(base + cap)
			nodes[i + 1] = lf
		}
		d := run(e, nodes, vp_of(ticks_to_points(inner), 10))
		testing.expectf(tt, d.code == .None, "grow %d: %v", id, d)
		shares := make([]i64, n)
		defer delete(shares)
		if d.code == .None {
			r := view(e.pub)
			for i in 0 ..< n {
				shares[i] = r[i + 1].logical.width - args[3 + 3 * i]
			}
		}
		strings.write_string(&b, "\"shares\":")
		write_ints(&b, shares)
	case "snap":
		scale, left, width := args[0], args[1], args[2]
		nodes := []Node{root_node(.Row)}
		d := run(e, nodes, Viewport{ticks_to_points(left), 0, ticks_to_points(width), 1}, int(scale))
		testing.expectf(tt, d.code == .None, "snap %d: %v", id, d)
		start, span := i64(0), i64(0)
		if d.code == .None {
			r := view(e.pub)[0]
			start = i64(r.snapped.left * f32(scale))
			span = i64(r.snapped.width * f32(scale))
		}
		fmt.sbprintf(&b, "\"start\":%d,\"span\":%d", start, span)
	case "align":
		mode, inner, size := args[0], args[1], args[2]
		nodes := []Node{root_node(.Column), leaf_node(0, ticks_to_points(size), 1)}
		nodes[0].align = Align(mode)
		d := run(e, nodes, vp_of(ticks_to_points(inner), 10))
		testing.expectf(tt, d.code == .None, "align %d: %v", id, d)
		off, w := i64(0), i64(0)
		if d.code == .None {
			r := view(e.pub)[1]
			off, w = r.logical.left, r.logical.width
		}
		fmt.sbprintf(&b, "\"off\":%d,\"w\":%d", off, w)
	case:
		testing.expectf(tt, false, "unknown manifest kind %q", kind)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(test)
lean_oracle_vectors :: proc(tt: ^testing.T) {
	cpath, ok1 := env_path(tt, "LAYOUT_CASES")
	opath, ok2 := env_path(tt, "LAYOUT_ORACLE")
	dir, ok3 := env_path(tt, "LAYOUT_ACTUALS")
	defer delete(cpath)
	defer delete(opath)
	defer delete(dir)
	if !(ok1 && ok2 && ok3) {
		return
	}
	cdata, cerr := os.read_entire_file(cpath, context.allocator)
	if !testing.expectf(tt, cerr == nil && len(cdata) > 0, "cases unreadable or empty: %v", cerr) {
		return
	}
	defer delete(cdata)
	odata, oerr := os.read_entire_file(opath, context.allocator)
	if !testing.expectf(tt, oerr == nil && len(odata) > 0, "oracle unreadable or empty: %v", oerr) {
		return
	}
	defer delete(odata)
	cases := split_nonempty(string(cdata))
	defer delete(cases)
	oracle := split_nonempty(string(odata))
	defer delete(oracle)
	if !testing.expectf(tt, len(cases) > 0 && len(oracle) == len(cases) + 1, "oracle has %d lines for %d cases", len(oracle), len(cases)) {
		return
	}
	e := env_make(256)
	defer env_free(&e)
	actual: strings.Builder
	defer strings.builder_destroy(&actual)
	mismatches := 0
	for line, i in cases {
		row := oracle_case(tt, &e, line)
		defer delete(row)
		strings.write_string(&actual, row)
		strings.write_byte(&actual, '\n')
		if row != oracle[i] {
			mismatches += 1
			if mismatches <= 5 {
				testing.expectf(tt, false, "case %d diverges:\n  manifest %s\n  actual   %s\n  oracle   %s", i, line, row, oracle[i])
			}
		}
	}
	testing.expectf(tt, mismatches == 0, "%d of %d oracle rows diverge", mismatches, len(cases))
	path := fmt.tprintf("%s/oracle.jsonl", dir)
	werr := os.write_entire_file(path, transmute([]byte)strings.to_string(actual))
	testing.expectf(tt, werr == nil, "cannot write actuals %s: %v", path, werr)
}
